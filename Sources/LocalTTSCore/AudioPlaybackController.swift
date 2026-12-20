import AVFoundation
import Foundation

public final class AudioPlaybackController: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.localtts.audio", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var configurationObserver: (any NSObjectProtocol)?
    private var configurationCallback: (@Sendable () -> Void)?
    private var finishedCallback: (@Sendable (UInt64) -> Void)?
    private var generation: UInt64 = 0
    private var pendingBuffers = 0
    private var streamFinished = false
    private var activity: (any NSObjectProtocol)?

    public init() { audioQueue.setSpecific(key: queueKey, value: true) }

    deinit { synchronized { tearDown() } }

    public var onConfigurationChange: (@Sendable () -> Void)? {
        get { synchronized { configurationCallback } }
        set { synchronized { configurationCallback = newValue } }
    }

    public var isEngineRunning: Bool {
        synchronized { engine?.isRunning == true }
    }

    func beginSynthesisActivity() {
        synchronized { beginActivity() }
    }

    public func beginSession(sampleRate: Double, onFinished: @escaping @Sendable (UInt64) -> Void) throws -> UInt64 {
        try synchronized {
            generation &+= 1
            tearDown(endActivity: false)
            guard sampleRate.isFinite, sampleRate > 0,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                             channels: 1, interleaved: false) else {
                tearDown()
                throw PlaybackError.invalidFormat
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            // AVAudioEngine connects its main mixer to the default hardware output.
            self.engine = engine
            self.player = player
            self.format = format
            let session = generation
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    guard let self, generation == session, self.engine != nil else { return }
                    generation &+= 1
                    tearDown()
                    configurationCallback?()
                }
            }
            engine.prepare()
            do { try engine.start() }
            catch {
                tearDown()
                throw error
            }
            finishedCallback = onFinished
            player.play()
            beginActivity()
            return session
        }
    }

    public func enqueueInt16PCM(_ data: Data, generation session: UInt64) {
        guard !data.isEmpty, data.count.isMultiple(of: 2), let frameCount = AVAudioFrameCount(exactly: data.count / 2) else { return }
        audioQueue.async { [weak self] in
            guard let self, generation == session, !streamFinished, let player, let format,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
                  let samples = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = frameCount
            data.withUnsafeBytes { bytes in
                for frame in 0..<Int(frameCount) {
                    let offset = frame * 2
                    let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                    samples[frame] = Float(Int16(bitPattern: bits)) / 32768
                }
            }
            pendingBuffers += 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    guard let self, generation == session, self.engine != nil else { return }
                    pendingBuffers -= 1
                    finishIfDrained()
                }
            }
        }
    }

    public func finishStream(generation session: UInt64) {
        audioQueue.async { [weak self] in
            guard let self, generation == session, engine != nil else { return }
            streamFinished = true
            finishIfDrained()
        }
    }

    public func stop() {
        synchronized {
            generation &+= 1
            tearDown()
        }
    }

    func stopIfCurrent(generation session: UInt64) {
        synchronized {
            guard generation == session else { return }
            generation &+= 1
            tearDown()
        }
    }

    func simulateConfigurationChangeForTesting() {
        let activeEngine = synchronized { engine }
        guard let activeEngine else { return }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: activeEngine)
    }

    private func synchronized<T>(_ operation: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try operation() }
        return try audioQueue.sync(execute: operation)
    }

    private func finishIfDrained() {
        guard streamFinished, pendingBuffers == 0 else { return }
        let callback = finishedCallback
        let session = generation
        tearDown()
        callback?(session)
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "LocalTTS audio playback"
        )
    }

    private func tearDown(endActivity: Bool = true) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        format = nil
        finishedCallback = nil
        pendingBuffers = 0
        streamFinished = false
        if endActivity, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}

private enum PlaybackError: LocalizedError {
    case invalidFormat
    var errorDescription: String? { "The voice has an unsupported audio format." }
}
