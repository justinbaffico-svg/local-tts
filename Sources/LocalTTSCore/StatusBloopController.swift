import AVFoundation
import Dispatch
import Foundation

/// A soft "still thinking" cue. Strictly output-only: it never opens any audio capture path.
///
/// It is silent unless it is handed an affirmative signal (`setThinkingSignal(true, enabled: true, ...)`).
/// It holds no audio engine and no timer while silent, and it tears its engine down after every pulse so
/// CoreAudio stays idle between pulses. `stopBeforeSpeech()` synchronously silences it so a bloop can never
/// overlap or follow speech.
public final class StatusBloopController: @unchecked Sendable {
    public enum SignalState: Equatable, Sendable {
        case silent
        case thinking
    }

    public static let pulseDurationSeconds = 0.095
    public static let intervalRange: ClosedRange<Double> = 1.5 ... 8.0
    public static let volumeRange: ClosedRange<Double> = 0.05 ... 0.5

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "LocalTTS.StatusBloopController", qos: .utility)
    private let playsAudio: Bool

    private var _state: SignalState = .silent
    private var _bloopCount = 0
    private var generation: UInt64 = 0
    private var repeatTimer: DispatchSourceTimer?
    private var deadlineTimer: DispatchSourceTimer?
    private var currentVolume = 0.18
    private var stateChangedCallback: (@Sendable (SignalState) -> Void)?

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var engineToken: UInt64 = 0

    /// - Parameter playsAudio: Pass `false` in tests to count pulses without producing any sound.
    public init(playsAudio: Bool = true) {
        self.playsAudio = playsAudio
    }

    deinit {
        lock.lock()
        _ = silenceLocked()
        lock.unlock()
    }

    // MARK: Observation

    public var onStateChanged: (@Sendable (SignalState) -> Void)? {
        get { lock.withLock { stateChangedCallback } }
        set { lock.withLock { stateChangedCallback = newValue } }
    }

    public var state: SignalState { lock.withLock { _state } }
    public var isThinkingActive: Bool { lock.withLock { _state == .thinking } }
    /// Number of pulses triggered (including previews), independent of whether audio hardware was available.
    public var bloopCount: Int { lock.withLock { _bloopCount } }

    // MARK: Control

    public func setThinkingSignal(
        _ active: Bool,
        enabled: Bool,
        intervalSeconds: Double = 2.5,
        volume: Double = 0.18,
        maxDurationSeconds: Double = 120
    ) {
        let notification: ((@Sendable (SignalState) -> Void)?, SignalState)? = lock.withLock {
            guard active, enabled else {
                let changed = silenceLocked()
                return changed ? (stateChangedCallback, .silent) : nil
            }
            let interval = Self.clamp(intervalSeconds, Self.intervalRange, fallback: 2.5)
            let level = Self.clamp(volume, Self.volumeRange, fallback: 0.18)
            let limit = Self.clamp(maxDurationSeconds, 0.5 ... 3_600, fallback: 120)

            if _state == .thinking {
                currentVolume = level
                return nil
            }

            generation &+= 1
            let current = generation
            _state = .thinking
            currentVolume = level
            emitPulseLocked(volume: level)

            let repeating = DispatchSource.makeTimerSource(queue: queue)
            repeating.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
            repeating.setEventHandler { [weak self] in self?.repeatFired(generation: current) }
            repeatTimer = repeating
            repeating.resume()

            let deadline = DispatchSource.makeTimerSource(queue: queue)
            deadline.schedule(deadline: .now() + limit)
            deadline.setEventHandler { [weak self] in self?.deadlineFired(generation: current) }
            deadlineTimer = deadline
            deadline.resume()
            return (stateChangedCallback, .thinking)
        }
        if let notification { notification.0?(notification.1) }
    }

    /// Synchronous. When this returns, no timer is pending, the state is `.silent`, and no engine is running.
    public func stopBeforeSpeech() {
        let notification: ((@Sendable (SignalState) -> Void)?, SignalState)? = lock.withLock {
            let changed = silenceLocked()
            return changed ? (stateChangedCallback, .silent) : nil
        }
        if let notification { notification.0?(notification.1) }
    }

    /// One pulse for the Settings "Test Bloop" button. Does not start the thinking loop.
    public func previewOnce(volume: Double = 0.18) {
        lock.lock()
        defer { lock.unlock() }
        emitPulseLocked(volume: Self.clamp(volume, Self.volumeRange, fallback: 0.18))
    }

    // MARK: Internals (lock held)

    @discardableResult
    private func silenceLocked() -> Bool {
        let wasThinking = _state != .silent
        generation &+= 1
        _state = .silent
        repeatTimer?.cancel()
        repeatTimer = nil
        deadlineTimer?.cancel()
        deadlineTimer = nil
        teardownEngineLocked()
        return wasThinking
    }

    private func repeatFired(generation fired: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == fired, _state == .thinking else { return }
        emitPulseLocked(volume: currentVolume)
    }

    private func deadlineFired(generation fired: UInt64) {
        let notification: ((@Sendable (SignalState) -> Void)?, SignalState)? = lock.withLock {
            guard generation == fired else { return nil }
            let changed = silenceLocked()
            return changed ? (stateChangedCallback, .silent) : nil
        }
        if let notification { notification.0?(notification.1) }
    }

    private func emitPulseLocked(volume: Double) {
        _bloopCount += 1
        guard playsAudio else { return }
        teardownEngineLocked()

        let sampleRate = 44_100.0
        let samples = Self.renderPulseSamples(volume: volume, sampleRate: sampleRate)
        guard !samples.isEmpty,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        do {
            try newEngine.start()
        } catch {
            return // No usable output device: stay silent rather than fail.
        }

        engineToken &+= 1
        let token = engineToken
        engine = newEngine
        player = newPlayer
        let callbackQueue = queue
        newPlayer.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            callbackQueue.async { self.finishPulse(token: token) }
        }
        newPlayer.play()
        // Safety net in case the completion callback never arrives.
        queue.asyncAfter(deadline: .now() + Self.pulseDurationSeconds + 0.5) { [weak self] in
            self?.finishPulse(token: token)
        }
    }

    private func finishPulse(token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard engineToken == token else { return }
        teardownEngineLocked()
    }

    private func teardownEngineLocked() {
        player?.stop()
        engine?.stop()
        if let engine, let player { engine.detach(player) }
        player = nil
        engine = nil
    }

    // MARK: Rendering

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// A ~95 ms two-tone sine (523.25 Hz gliding to 659.25 Hz) with raised-cosine fades at both ends,
    /// so it starts and ends at exactly zero and cannot click.
    public static func renderPulseSamples(volume: Double, sampleRate: Double = 44_100) -> [Float] {
        let level = clamp(volume, volumeRange, fallback: 0.18)
        let total = Int(pulseDurationSeconds * sampleRate)
        guard total > 4 else { return [] }
        let fadeIn = max(1, Int(0.012 * sampleRate))
        let fadeOut = max(1, Int(0.030 * sampleRate))
        let glide = max(1, Int(0.010 * sampleRate))
        let lowTone = 523.25
        let highTone = 659.25
        let midpoint = total / 2

        var output = [Float](repeating: 0, count: total)
        var phase = 0.0
        for index in 0 ..< total {
            let t = min(max(Double(index - (midpoint - glide / 2)) / Double(glide), 0), 1)
            let blend = t * t * (3 - 2 * t)
            let frequency = lowTone + (highTone - lowTone) * blend
            phase += 2 * Double.pi * frequency / sampleRate

            var envelope = 1.0
            if index < fadeIn {
                envelope = 0.5 * (1 - cos(Double.pi * Double(index) / Double(fadeIn)))
            }
            let remaining = total - 1 - index
            if remaining < fadeOut {
                let tail = 0.5 * (1 - cos(Double.pi * Double(remaining) / Double(fadeOut)))
                envelope = min(envelope, tail)
            }
            output[index] = Float(sin(phase) * envelope * level)
        }
        return output
    }
}
