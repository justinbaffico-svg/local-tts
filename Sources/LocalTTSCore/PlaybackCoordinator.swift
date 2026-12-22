import Combine
import Foundation
import os

@MainActor
public final class PlaybackCoordinator: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle, synthesizing, playing, paused, stopped, error(String)
    }

    @Published public private(set) var state: State = .idle
    @Published public var selectedEngineID: String {
        didSet {
            guard selectedEngineID != oldValue else { return }
            defaults.set(selectedEngineID, forKey: "selectedEngineID")
            refreshVoices()
        }
    }
    @Published public var selectedVoiceID: String {
        didSet { defaults.set(selectedVoiceID, forKey: "selectedVoiceID") }
    }
    @Published public var speed: Double {
        didSet {
            let clamped = SynthesisRequest.clampSpeed(speed)
            if speed != clamped { speed = clamped }
            defaults.set(clamped, forKey: "speed")
            utteranceRateOverride = nil
            audioController.setPlaybackRate(clamped)
        }
    }
    @Published public private(set) var availableEngines: [TTSEngineDescriptor] = []
    @Published public private(set) var availableVoices: [TTSVoice] = []
    @Published public private(set) var outputDeviceName: String
    @Published public private(set) var lastMetrics: SynthesisMetrics?
    @Published public private(set) var activeHighlightRange: NSRange?
    @Published public private(set) var activeSegmentIndex: Int?
    @Published public private(set) var totalSegmentCount = 0
    @Published public private(set) var statusDetail: String?
    @Published public private(set) var lastError: ActionableError?
    @Published public var autoResumeOnOutputChange: Bool {
        didSet { defaults.set(autoResumeOnOutputChange, forKey: "autoResumeOnOutputChange") }
    }

    public var needsModelSetup: Bool { availableVoices.isEmpty }
    public var onBeforeSpeech: (@MainActor () -> Void)?
    public var onBeforeAudioPlaybackStart: (@MainActor () -> Void)?
    public private(set) var spokenText = ""
    public let audioController: AudioPlaybackController

    private struct Speech {
        let text: String
        var speedOverride: Double? = nil
        var voiceIDOverride: String? = nil
        var sourceLabel: String? = nil
    }

    private struct VoiceSelection: Sendable {
        let engine: any TTSEngine
        let voice: TTSVoice
    }

    private let registry: EngineRegistry
    private let defaults: UserDefaults
    private let monitor = AudioDeviceMonitor()
    private var lastOutputSnapshot: AudioOutputDeviceSnapshot
    private var synthesisTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var playbackGeneration: UInt64?
    private var isShutdown = false
    private var segments: [SpeechSegment] = []
    private var voiceSelection: VoiceSelection?
    private var pendingSpeech: [Speech] = []
    private var lastAttemptedSpeech: Speech?
    private var sourceLabel: String?
    private var isExternalUtterance: Bool { sourceLabel != nil }
    private var utteranceRateOverride: Double?
    private var needsRecoveryOnResume = false
    private var isAwaitingOutputRecovery = false
    private var pendingRecoverySegmentIndex: Int?
    private var deferredSegmentIndex: Int?
    private var recoveries: [ContinuousClock.Instant] = []

    public init(registry: EngineRegistry = EngineRegistry(),
                audioController: AudioPlaybackController = AudioPlaybackController(), userDefaults: UserDefaults = .standard) {
        self.registry = registry
        self.audioController = audioController
        defaults = userDefaults
        selectedEngineID = userDefaults.string(forKey: "selectedEngineID") ?? ""
        selectedVoiceID = userDefaults.string(forKey: "selectedVoiceID") ?? ""
        speed = SynthesisRequest.clampSpeed((userDefaults.object(forKey: "speed") as? Double) ?? 1)
        autoResumeOnOutputChange = userDefaults.object(forKey: "autoResumeOnOutputChange") as? Bool ?? true
        let initialOutput = AudioDeviceMonitor.currentOutputDevice()
        lastOutputSnapshot = initialOutput
        outputDeviceName = initialOutput.deviceName
        audioController.setPlaybackRate(speed)
        refreshEnginesAndVoices()
        monitor.startMonitoringOutput { [weak self] output in
            DispatchQueue.main.async { [weak self] in
                guard let self, !isShutdown else { return }
                guard output != lastOutputSnapshot else { return }
                lastOutputSnapshot = output
                outputDeviceName = output.deviceName
                if state == .playing || state == .synthesizing || state == .paused || isAwaitingOutputRecovery {
                    handleOutputChange()
                }
            }
        }
    }

    public func refreshEnginesAndVoices() {
        availableEngines = registry.engines.map(\.descriptor)
        if !availableEngines.contains(where: { $0.id == selectedEngineID }) {
            selectedEngineID = registry.defaultAvailableEngine?.descriptor.id ?? availableEngines.first?.id ?? ""
        }
        refreshVoices()
    }

    public func speak(_ text: String) {
        guard !isShutdown else { return }
        pendingSpeech.removeAll()
        startUtterance(Speech(text: text))
    }

    public func speakExternal(
        _ text: String, speedOverride: Double? = nil, voiceIDOverride: String? = nil,
        interrupt: Bool = true, sourceLabel: String = "Background Inbox"
    ) {
        guard !isShutdown else { return }
        let speech = Speech(text: text, speedOverride: speedOverride, voiceIDOverride: voiceIDOverride, sourceLabel: sourceLabel)
        if !interrupt, state == .synthesizing || state == .playing || state == .paused {
            if pendingSpeech.count < 32 { pendingSpeech.append(speech) }
            return
        }
        pendingSpeech.removeAll()
        startUtterance(speech)
    }

    public func pause() {
        guard state == .playing, audioController.pause() else { return }
        state = .paused
    }

    public func resume() {
        guard state == .paused else { return }
        onBeforeSpeech?()
        do {
            let resumed = try !needsRecoveryOnResume && audioController.resume()
            if !resumed {
                restartPlayback(at: activeSegmentIndex ?? 0)
            } else {
                if let deferredSegmentIndex { showSegment(deferredSegmentIndex) }
                deferredSegmentIndex = nil
                statusDetail = speakingDetail
                state = .playing
            }
        } catch {
            fail(with: recoveryError(for: error))
        }
    }

    public func togglePauseResume() {
        switch state {
        case .playing: pause()
        case .paused: resume()
        default: break
        }
    }

    public func skipToNextSegment() { skip(by: 1) }

    public func skipToPreviousSegment() { skip(by: -1) }

    public func stop() {
        interrupt()
        clearUtterance()
        pendingSpeech.removeAll()
        statusDetail = nil
        lastError = nil
        state = .stopped
    }

    public func shutdown() {
        isShutdown = true
        stop()
        monitor.stopMonitoring()
        for engine in registry.engines {
            (engine as? PiperEngine)?.stopAndReapActiveRuns()
        }
    }

    private var speakingDetail: String? {
        sourceLabel.map { "Speaking from \($0)" }
    }

    private var pausedOutputChangeDetail: String {
        "Output changed to \(outputDeviceName) — press Resume to continue"
    }

    private func refreshVoices() {
        availableVoices = registry.engine(withID: selectedEngineID)?.availableVoices() ?? []
        if let firstVoice = availableVoices.first,
           !availableVoices.contains(where: { $0.id == selectedVoiceID }) {
            selectedVoiceID = firstVoice.id
        }
    }

    @discardableResult
    public func retryLastUtterance() -> Bool {
        guard !isShutdown, let speech = lastAttemptedSpeech else { return false }
        pendingSpeech.removeAll()
        startUtterance(speech)
        return true
    }

    private func startUtterance(_ speech: Speech) {
        onBeforeSpeech?()
        lastAttemptedSpeech = speech
        interrupt()
        clearUtterance()
        lastMetrics = nil
        lastError = nil
        statusDetail = nil

        let segments = TextSegmenter.segment(speech.text)
        guard !segments.isEmpty else {
            fail(with: recoveryError(for: TTSEngineError.emptyInput))
            return
        }
        guard !needsModelSetup else {
            fail(with: ActionableError(
                title: "No Voice Model Installed",
                message: "LocalTTS does not bundle a voice model. Download a curated voice or select an existing local Piper model to speak.",
                recoverySuggestion: "Open Voices to download or import a compatible model.",
                actionTitle: "Set Up Voice…", action: .openModelSetup
            ))
            return
        }
        guard let engine = registry.engine(withID: selectedEngineID), engine.descriptor.isAvailable else {
            let detail = availableEngines.first { $0.id == selectedEngineID }?.statusNote ?? "No speech engine is available."
            fail(with: recoveryError(for: TTSEngineError.engineUnavailable(detail)))
            return
        }
        let voiceID = speech.voiceIDOverride ?? selectedVoiceID
        guard let voice = availableVoices.first(where: { $0.id == voiceID }) else {
            fail(with: recoveryError(for: TTSEngineError.voiceNotFound(voiceID)))
            return
        }

        spokenText = speech.text
        self.segments = segments
        totalSegmentCount = segments.count
        voiceSelection = VoiceSelection(engine: engine, voice: voice)
        sourceLabel = speech.sourceLabel
        utteranceRateOverride = speech.speedOverride.map(SynthesisRequest.clampSpeed)
        statusDetail = speakingDetail
        startPlayback(at: 0)
    }

    private func startPlayback(at index: Int) {
        guard let voiceSelection else { return }
        let utterance = generation
        let remaining = segments[index...]
        let controller = audioController
        let progress = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        audioController.beginSynthesisActivity()
        audioController.onConfigurationChange = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == utterance else { return }
                handleOutputChange()
            }
        }
        state = .synthesizing

        synthesisTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer { progress.continuation.finish() }
            do {
                let result = try await Self.stream(
                    remaining, selection: voiceSelection, controller: controller, completions: progress.stream
                ) { [weak self] format in
                    guard let self else { throw CancellationError() }
                    return try await beginAudio(
                        format: format, utterance: utterance, completions: progress.continuation
                    )
                }
                await MainActor.run { [weak self] in
                    guard let self, generation == utterance else { return }
                    lastMetrics = result.metrics
                    synthesisTask = nil
                    audioController.finishStream(generation: result.session)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, generation == utterance else { return }
                    fail(with: recoveryError(for: error))
                }
            }
        }
    }

    private nonisolated static func stream(
        _ segments: ArraySlice<SpeechSegment>, selection: VoiceSelection, controller: AudioPlaybackController,
        completions: AsyncStream<Int>, beginAudio: @Sendable (AudioStreamFormat) async throws -> UInt64
    ) async throws -> (metrics: SynthesisMetrics, session: UInt64) {
        let started = ContinuousClock.now
        let piperPID = OSAllocatedUnfairLock(initialState: Optional<Int32>.none)
        let maxSegmentsAhead = 3
        var completed = segments.startIndex - 1
        var completionIterator = completions.makeAsyncIterator()
        var session: UInt64?
        var format: AudioStreamFormat?
        var timeToFirstAudio: Double?
        var synthesisTime: Duration = .zero
        var byteCount = 0

        for segment in segments {
            while segment.id > completed + maxSegmentsAhead {
                guard let index = await completionIterator.next() else { throw CancellationError() }
                completed = max(completed, index)
            }
            try Task.checkCancellation()
            let segmentStarted = ContinuousClock.now
            let request = SynthesisRequest(text: segment.text, voice: selection.voice, speed: 1)
            let stream = if let piper = selection.engine as? PiperEngine {
                piper.synthesizeStream(request, onProcessStarted: { pid in piperPID.withLock { $0 = pid } })
            } else {
                selection.engine.synthesizeStream(request)
            }
            var sawAudio = false
            var markedEnd = false
            for try await chunk in stream {
                try Task.checkCancellation()
                if !chunk.pcmData.isEmpty {
                    guard chunk.format.channels == 1, chunk.format.bytesPerSample == 2,
                          chunk.pcmData.count.isMultiple(of: 2), format == nil || chunk.format == format else {
                        throw TTSEngineError.synthesisFailed(exitCode: 0, stderr: "Unsupported or changing PCM format.")
                    }
                    if session == nil {
                        session = try await beginAudio(chunk.format)
                        format = chunk.format
                    }
                    sawAudio = true
                    byteCount += chunk.pcmData.count
                }
                if let session, sawAudio, !chunk.pcmData.isEmpty || chunk.isFinal {
                    controller.enqueueInt16PCM(chunk.pcmData, generation: session,
                                               segmentIndex: segment.id, isSegmentEnd: chunk.isFinal)
                    if timeToFirstAudio == nil { timeToFirstAudio = milliseconds(started.duration(to: .now)) }
                    markedEnd = chunk.isFinal
                }
            }
            try Task.checkCancellation()
            guard let session, sawAudio else {
                throw TTSEngineError.synthesisFailed(exitCode: 0, stderr: "The engine returned no audio.")
            }
            if !markedEnd {
                controller.enqueueInt16PCM(Data(), generation: session, segmentIndex: segment.id, isSegmentEnd: true)
            }
            synthesisTime += segmentStarted.duration(to: .now)
        }

        guard let session, let format, let timeToFirstAudio else {
            throw TTSEngineError.synthesisFailed(exitCode: 0, stderr: "The engine returned no audio.")
        }
        let duration = Double(byteCount) / (2 * format.sampleRate)
        let elapsed = milliseconds(synthesisTime)
        return (SynthesisMetrics(timeToFirstAudioMs: timeToFirstAudio, totalSynthesisMs: elapsed,
                                 audioDurationSeconds: duration, realTimeFactor: elapsed / (duration * 1000),
                                 byteCount: byteCount, piperPID: piperPID.withLock { $0 }), session)
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    private func beginAudio(
        format: AudioStreamFormat, utterance: UInt64, completions: AsyncStream<Int>.Continuation
    ) throws -> UInt64 {
        guard generation == utterance, !Task.isCancelled else { throw CancellationError() }
        onBeforeAudioPlaybackStart?()
        let session = try audioController.beginSession(
            sampleRate: format.sampleRate, initialRate: utteranceRateOverride ?? speed,
            onSegmentStarted: { [weak self] session, index in
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == utterance, playbackGeneration == session else { return }
                    if state == .paused {
                        deferredSegmentIndex = index
                    } else {
                        showSegment(index)
                        if state != .playing {
                            statusDetail = speakingDetail
                            state = .playing
                        }
                    }
                }
            },
            onSegmentCompleted: { _, index in completions.yield(index) },
            onFinished: { [weak self] session in
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == utterance, playbackGeneration == session else { return }
                    finishedUtterance()
                }
            }
        )
        playbackGeneration = session
        return session
    }

    private func showSegment(_ index: Int) {
        activeSegmentIndex = index
        activeHighlightRange = isExternalUtterance ? nil : segments[index].utf16Range
    }

    private func skip(by offset: Int) {
        guard state == .playing || state == .paused else { return }
        if state == .playing { onBeforeSpeech?() }
        let current = activeSegmentIndex ?? 0
        let target = min(segments.count - 1, max(0, current + offset))
        guard target != current else { return }
        if state == .paused {
            interrupt()
            showSegment(target)
            needsRecoveryOnResume = true
        } else {
            restartPlayback(at: target)
        }
    }

    private func restartPlayback(at index: Int) {
        interrupt()
        showSegment(index)
        statusDetail = speakingDetail
        startPlayback(at: index)
    }

    private func handleOutputChange() {
        let currentOutput = AudioDeviceMonitor.currentOutputDevice()
        lastOutputSnapshot = currentOutput
        outputDeviceName = currentOutput.deviceName
        guard state == .playing || state == .synthesizing || state == .paused || isAwaitingOutputRecovery else { return }
        guard autoResumeOnOutputChange else {
            stop()
            statusDetail = "Output changed — playback stopped"
            return
        }
        if state == .paused {
            interrupt()
            needsRecoveryOnResume = true
            statusDetail = pausedOutputChangeDetail
            return
        }

        let alreadyDebouncing = isAwaitingOutputRecovery
        let index = pendingRecoverySegmentIndex ?? activeSegmentIndex ?? 0
        if !alreadyDebouncing {
            let now = ContinuousClock.now
            recoveries.removeAll { $0.duration(to: now) >= .seconds(5) }
            guard recoveries.count < 2 else {
                fail(with: ActionableError(
                    title: "Audio Output Kept Changing", message: "Playback stopped after repeated changes to the audio output.",
                    recoverySuggestion: "Choose a stable output device, then try playback again.",
                    actionTitle: "Retry Playback", action: .retryPlayback
                ))
                return
            }
            recoveries.append(now)
        }
        interrupt()
        isAwaitingOutputRecovery = true
        pendingRecoverySegmentIndex = index
        statusDetail = "Audio output changed — resuming on \(outputDeviceName)…"
        state = .synthesizing
        let utterance = generation
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            guard let self, generation == utterance else { return }
            recoveryTask = nil
            isAwaitingOutputRecovery = false
            pendingRecoverySegmentIndex = nil
            guard autoResumeOnOutputChange else {
                stop()
                statusDetail = "Output changed — playback stopped"
                return
            }
            onBeforeSpeech?()
            startPlayback(at: index)
        }
    }

    private func finishedUtterance() {
        playbackGeneration = nil
        audioController.onConfigurationChange = nil
        clearUtterance()
        statusDetail = nil
        if pendingSpeech.isEmpty {
            state = .idle
        } else {
            startUtterance(pendingSpeech.removeFirst())
        }
    }

    private func clearUtterance() {
        segments = []
        spokenText = ""
        activeHighlightRange = nil
        activeSegmentIndex = nil
        totalSegmentCount = 0
        sourceLabel = nil
        voiceSelection = nil
        utteranceRateOverride = nil
        audioController.setPlaybackRate(speed)
    }

    private func interrupt() {
        generation &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        playbackGeneration = nil
        needsRecoveryOnResume = false
        isAwaitingOutputRecovery = false
        pendingRecoverySegmentIndex = nil
        deferredSegmentIndex = nil
        audioController.stop()
        audioController.onConfigurationChange = nil
    }

    private func fail(with error: ActionableError) {
        interrupt()
        clearUtterance()
        pendingSpeech.removeAll()
        statusDetail = nil
        lastError = error
        state = .error(error.message)
    }

    private func recoveryError(for error: any Error) -> ActionableError {
        let message = error.localizedDescription
        switch error as? TTSEngineError {
        case .emptyInput:
            return ActionableError(title: "No Text to Speak", message: "Paste or open some text to play.",
                                   recoverySuggestion: "Add text to the editor and try again.")
        case .engineUnavailable:
            return ActionableError(title: "Speech Engine Unavailable", message: message,
                                   recoverySuggestion: "Check the speech engine and voice paths in Settings.",
                                   actionTitle: "Open Settings…", action: .openSettings)
        case .voiceNotFound:
            return ActionableError(title: "Voice Model Unavailable", message: message,
                                   recoverySuggestion: "Choose an installed voice or relink the model in Voices.",
                                   actionTitle: "Open Voices…", action: .openVoices)
        default:
            return ActionableError(title: "Playback Failed", message: message,
                                   recoverySuggestion: "Retry playback.",
                                   actionTitle: "Retry Playback", action: .retryPlayback)
        }
    }
}
