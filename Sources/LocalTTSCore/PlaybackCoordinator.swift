import Combine
import Foundation
import os

@MainActor
public final class PlaybackCoordinator: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle, synthesizing, playing, stopped, error(String)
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
        }
    }
    @Published public private(set) var availableEngines: [TTSEngineDescriptor] = []
    @Published public private(set) var availableVoices: [TTSVoice] = []
    @Published public private(set) var outputDeviceName: String
    @Published public private(set) var lastMetrics: SynthesisMetrics?

    public let audioController: AudioPlaybackController
    private let registry: EngineRegistry
    private let defaults: UserDefaults
    private let monitor = AudioDeviceMonitor()
    private var synthesisTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var playbackGeneration: UInt64?
    private var isShutdown = false

    public init(registry: EngineRegistry = EngineRegistry(),
                audioController: AudioPlaybackController = AudioPlaybackController(), userDefaults: UserDefaults = .standard) {
        self.registry = registry
        self.audioController = audioController
        defaults = userDefaults
        selectedEngineID = userDefaults.string(forKey: "selectedEngineID") ?? ""
        selectedVoiceID = userDefaults.string(forKey: "selectedVoiceID") ?? ""
        speed = SynthesisRequest.clampSpeed((userDefaults.object(forKey: "speed") as? Double) ?? 1)
        outputDeviceName = AudioDeviceMonitor.currentOutputDevice().deviceName
        refreshEnginesAndVoices()
        monitor.startMonitoringOutput { [weak self] output in
            Task { @MainActor [weak self] in
                guard let self, !isShutdown else { return }
                outputDeviceName = output.deviceName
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

    private func refreshVoices() {
        availableVoices = registry.engine(withID: selectedEngineID)?.availableVoices() ?? []
        if let firstVoice = availableVoices.first,
           !availableVoices.contains(where: { $0.id == selectedVoiceID }) {
            selectedVoiceID = firstVoice.id
        }
    }

    public func speak(_ text: String) {
        guard !isShutdown else { return }
        interrupt()
        lastMetrics = nil
        guard !PiperEngine.normalizeText(text).isEmpty else {
            state = .error(TTSEngineError.emptyInput.localizedDescription)
            return
        }
        guard let engine = registry.engine(withID: selectedEngineID), engine.descriptor.isAvailable else {
            state = .error(availableEngines.first { $0.id == selectedEngineID }?.statusNote ?? "No speech engine is available.")
            return
        }
        guard let voice = availableVoices.first(where: { $0.id == selectedVoiceID }) else {
            state = .error("No voice model is installed for \(engine.descriptor.displayName).")
            return
        }

        let utterance = generation
        let request = SynthesisRequest(text: text, voice: voice, speed: speed)
        let started = DispatchTime.now().uptimeNanoseconds
        let piperPID = OSAllocatedUnfairLock(initialState: Optional<Int32>.none)
        audioController.beginSynthesisActivity()
        audioController.onConfigurationChange = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == utterance else { return }
                interrupt()
                state = .stopped
            }
        }
        state = .synthesizing
        let controller = audioController
        synthesisTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let stream = if let piper = engine as? PiperEngine {
                piper.synthesizeStream(request, onProcessStarted: { pid in piperPID.withLock { $0 = pid } })
            } else {
                engine.synthesizeStream(request)
            }
            do {
                var firstAudio: Double?
                var activeSession: UInt64?
                var byteCount = 0
                var duration = 0.0
                for try await chunk in stream {
                    try Task.checkCancellation()
                    guard !chunk.pcmData.isEmpty else { continue }
                    guard chunk.format.channels == 1, chunk.format.bytesPerSample == 2,
                          chunk.pcmData.count.isMultiple(of: 2) else {
                        throw TTSEngineError.synthesisFailed(exitCode: 0, stderr: "Unsupported PCM format.")
                    }
                    if activeSession == nil {
                        let session = try controller.beginSession(sampleRate: chunk.format.sampleRate) { [weak self] session in
                            Task { @MainActor [weak self] in
                                guard let self, generation == utterance, playbackGeneration == session else { return }
                                playbackGeneration = nil
                                audioController.onConfigurationChange = nil
                                state = .idle
                            }
                        }
                        controller.enqueueInt16PCM(chunk.pcmData, generation: session)
                        firstAudio = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                        activeSession = session
                        let accepted = await MainActor.run { [weak self] () -> Bool in
                            guard let self, generation == utterance else { return false }
                            playbackGeneration = session
                            state = .playing
                            return true
                        }
                        if !accepted {
                            controller.stopIfCurrent(generation: session)
                            return
                        }
                    } else if let session = activeSession {
                        controller.enqueueInt16PCM(chunk.pcmData, generation: session)
                    }
                    byteCount += chunk.pcmData.count
                    duration += Double(chunk.pcmData.count) / (2 * chunk.format.sampleRate)
                }
                try Task.checkCancellation()
                guard let firstAudio, let session = activeSession else {
                    throw TTSEngineError.synthesisFailed(exitCode: 0, stderr: "The engine returned no audio.")
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                let metrics = SynthesisMetrics(timeToFirstAudioMs: firstAudio, totalSynthesisMs: elapsed,
                                               audioDurationSeconds: duration, realTimeFactor: elapsed / (duration * 1000),
                                               byteCount: byteCount, piperPID: piperPID.withLock { $0 })
                await MainActor.run { [weak self] in
                    guard let self, generation == utterance else { return }
                    lastMetrics = metrics
                    synthesisTask = nil
                    audioController.finishStream(generation: session)
                }
            } catch is CancellationError {
                return
            } catch TTSEngineError.cancelled {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, generation == utterance else { return }
                    interrupt()
                    state = .error(error.localizedDescription)
                }
            }
        }
    }

    public func stop() {
        interrupt()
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

    private func interrupt() {
        generation &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        playbackGeneration = nil
        audioController.stop()
        audioController.onConfigurationChange = nil
    }
}
