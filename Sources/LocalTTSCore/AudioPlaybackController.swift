import AVFoundation
import Foundation

public final class AudioPlaybackController: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.localtts.audio", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var timePitch: AVAudioUnitTimePitch?
    private var format: AVAudioFormat?
    private var configurationObserver: (any NSObjectProtocol)?
    private var configurationCallback: (@Sendable () -> Void)?
    private var finishedCallback: (@Sendable (UInt64) -> Void)?
    private var segmentStartedCallback: (@Sendable (UInt64, Int) -> Void)?
    private var segmentCompletedCallback: (@Sendable (UInt64, Int) -> Void)?
    private var currentSegmentIndex: Int?
    private var queuedSegments: [Int] = []
    private var pendingSegmentBuffers: [Int: Int] = [:]
    private var endedSegments: Set<Int> = []
    private var generation: UInt64 = 0
    private var pendingBuffers = 0
    private var streamFinished = false
    private var activity: (any NSObjectProtocol)?
    private var rate: Double = 1
    private var paused = false

    public init() { audioQueue.setSpecific(key: queueKey, value: true) }

    deinit { synchronized { tearDown() } }

    public var onConfigurationChange: (@Sendable () -> Void)? {
        get { synchronized { configurationCallback } }
        set { synchronized { configurationCallback = newValue } }
    }

    public var isEngineRunning: Bool {
        synchronized { engine?.isRunning == true }
    }

    public var playbackRate: Double { synchronized { rate } }

    public var isPaused: Bool { synchronized { paused } }

    public func setPlaybackRate(_ newRate: Double) {
        synchronized {
            rate = SynthesisRequest.clampSpeed(newRate)
            timePitch?.rate = Float(rate)
            timePitch?.pitch = 0
        }
    }

    public func pause() -> Bool {
        synchronized {
            guard engine != nil, !paused else { return false }
            player?.pause()
            paused = true
            endActivity()
            return true
        }
    }

    public func resume() throws -> Bool {
        try synchronized {
            guard let engine, paused else { return false }
            if !engine.isRunning { try engine.start() }
            player?.play()
            beginActivity()
            paused = false
            finishIfDrained()
            return true
        }
    }

    func beginSynthesisActivity() {
        synchronized { beginActivity() }
    }

    public func beginSession(sampleRate: Double, onFinished: @escaping @Sendable (UInt64) -> Void) throws -> UInt64 {
        try synchronized { try beginSession(sampleRate: sampleRate, initialRate: rate, onFinished: onFinished) }
    }

    public func beginSession(
        sampleRate: Double, initialRate: Double = 1,
        onSegmentStarted: (@Sendable (UInt64, Int) -> Void)? = nil,
        onSegmentCompleted: (@Sendable (UInt64, Int) -> Void)? = nil,
        onFinished: @escaping @Sendable (UInt64) -> Void
    ) throws -> UInt64 {
        try synchronized {
            generation &+= 1
            tearDown(endActivity: false)
            rate = SynthesisRequest.clampSpeed(initialRate)
            guard sampleRate.isFinite, sampleRate > 0,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                             channels: 1, interleaved: false) else {
                tearDown()
                throw PlaybackError.invalidFormat
            }
            let session = generation
            var lastStartError: Error?
            for attempt in 0..<3 {
                let engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                let timePitch = AVAudioUnitTimePitch()
                timePitch.rate = Float(rate)
                timePitch.pitch = 0
                engine.attach(player)
                engine.attach(timePitch)
                engine.connect(player, to: timePitch, format: format)
                engine.connect(timePitch, to: engine.mainMixerNode, format: format)
                // AVAudioEngine connects its main mixer to the default hardware output.
                self.engine = engine
                self.player = player
                self.timePitch = timePitch
                self.format = format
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
                do {
                    try engine.start()
                    lastStartError = nil
                    break
                } catch {
                    lastStartError = error
                    let nsError = error as NSError
                    let isTransientAudioInit = nsError.code == -10875 || nsError.code == -10868
                    tearDown(endActivity: false)
                    if isTransientAudioInit && attempt < 2 {
                        Thread.sleep(forTimeInterval: 0.12)
                        continue
                    }
                    endActivity()
                    throw error
                }
            }
            if let lastStartError {
                tearDown()
                throw lastStartError
            }
            finishedCallback = onFinished
            segmentStartedCallback = onSegmentStarted
            segmentCompletedCallback = onSegmentCompleted
            player?.play()
            beginActivity()
            return session
        }
    }

    public func enqueueInt16PCM(_ data: Data, generation session: UInt64) {
        enqueueInt16PCM(data, generation: session, segmentIndex: nil, isSegmentEnd: false)
    }

    public func enqueueInt16PCM(
        _ data: Data, generation session: UInt64, segmentIndex: Int? = nil, isSegmentEnd: Bool = false
    ) {
        guard data.count.isMultiple(of: 2), let frameCount = AVAudioFrameCount(exactly: data.count / 2),
              frameCount > 0 || (isSegmentEnd && segmentIndex != nil) else { return }
        audioQueue.async { [weak self] in
            guard let self, generation == session, !streamFinished, let player, let format else { return }
            if frameCount == 0, let segmentIndex {
                // A stream can report its final chunk after all of its PCM has already been scheduled.
                guard pendingSegmentBuffers[segmentIndex] != nil else { return }
                endedSegments.insert(segmentIndex)
                completeDrainedSegments(generation: session)
                return
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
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
            if let segmentIndex {
                pendingSegmentBuffers[segmentIndex, default: 0] += 1
                if isSegmentEnd { endedSegments.insert(segmentIndex) }
            }
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    guard let self, generation == session, self.engine != nil else { return }
                    pendingBuffers -= 1
                    if let segmentIndex {
                        pendingSegmentBuffers[segmentIndex, default: 0] -= 1
                        completeDrainedSegments(generation: session)
                    }
                    finishIfDrained()
                }
            }
            if let segmentIndex {
                if currentSegmentIndex == nil {
                    startSegment(segmentIndex, generation: session)
                } else if currentSegmentIndex != segmentIndex, queuedSegments.last != segmentIndex {
                    queuedSegments.append(segmentIndex)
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
        guard streamFinished, pendingBuffers == 0, !paused else { return }
        let callback = finishedCallback
        let session = generation
        tearDown()
        callback?(session)
    }

    private func startSegment(_ index: Int, generation session: UInt64) {
        currentSegmentIndex = index
        segmentStartedCallback?(session, index)
    }

    private func completeDrainedSegments(generation session: UInt64) {
        while generation == session, let index = currentSegmentIndex,
              endedSegments.contains(index), pendingSegmentBuffers[index] == 0 {
            currentSegmentIndex = nil
            endedSegments.remove(index)
            pendingSegmentBuffers.removeValue(forKey: index)
            segmentCompletedCallback?(session, index)
            guard generation == session, !queuedSegments.isEmpty else { return }
            startSegment(queuedSegments.removeFirst(), generation: session)
        }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "LocalTTS audio playback"
        )
    }

    private func endActivity() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }

    private func tearDown(endActivity: Bool = true) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        player?.stop()
        engine?.stop()
        engine?.reset()
        player = nil
        engine = nil
        timePitch = nil
        format = nil
        finishedCallback = nil
        segmentStartedCallback = nil
        segmentCompletedCallback = nil
        currentSegmentIndex = nil
        queuedSegments.removeAll()
        pendingSegmentBuffers.removeAll()
        endedSegments.removeAll()
        pendingBuffers = 0
        streamFinished = false
        paused = false
        if endActivity { self.endActivity() }
    }
}

private enum PlaybackError: LocalizedError {
    case invalidFormat
    var errorDescription: String? { "The voice has an unsupported audio format." }
}
