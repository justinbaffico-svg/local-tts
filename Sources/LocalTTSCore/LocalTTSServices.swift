import Combine
import Foundation
import os

@MainActor
public final class LocalTTSServices: ObservableObject {
    public let settings: AppSettings
    public let piperEngine: PiperEngine
    public let registry: EngineRegistry
    public let coordinator: PlaybackCoordinator
    public let voiceManager: VoiceManager
    public let huggingFaceResolver: HuggingFaceModelResolver
    public let inboxChannel: BackgroundInboxChannel
    public let statusBloop: StatusBloopController
    public let samplePlayer: SampleAudioPlayer

    @Published public private(set) var isThinkingSignalActive = false
    @Published public private(set) var isInboxActive = false
    @Published public private(set) var inboxErrorMessage: String?
    @Published public private(set) var modelDiagnostics: [ModelDiagnosticIssue] = []

    private struct InboxConfig: Equatable {
        let enabled: Bool
        let expandedPath: String
        let autoDelete: Bool
    }

    private let customDirectoryBox: OSAllocatedUnfairLock<URL?>
    private let linkedURLsBox: OSAllocatedUnfairLock<[URL]>
    private var subscriptions: Set<AnyCancellable> = []
    private var isShutdown = false
    private var activeInboxConfig: InboxConfig?
    private var inboxGeneration: UInt64 = 0

    public init(
        userDefaults: UserDefaults = .standard,
        piperExecutableURL: URL? = nil,
        modelsDirectories: [URL]? = nil,
        transport: any VoiceDownloadTransport = URLSessionVoiceDownloadTransport(),
        includeDevWorkspaceFallback: Bool = true,
        playsBloopAudio: Bool = true,
        catalog: [CatalogVoiceEntry] = CuratedVoiceCatalog.allVoices
    ) {
        let settings = AppSettings(userDefaults: userDefaults)
        self.settings = settings

        let env = ProcessInfo.processInfo.environment
        let envModelsURL: URL? = {
            guard let raw = env["LOCAL_TTS_MODELS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            return LocalModelImporter.isInsideAppBundle(url) ? nil : url
        }()
        let exclusiveEnvModels = modelsDirectories == nil && env["LOCAL_TTS_EXCLUSIVE_MODELS_DIR"] == "1" && envModelsURL != nil

        let effectiveModelsDirectories = modelsDirectories ?? (exclusiveEnvModels ? [envModelsURL!] : nil)
        let effectiveWorkspaceFallback = includeDevWorkspaceFallback && !exclusiveEnvModels
        let includeLinkedWhenOverridden = !exclusiveEnvModels

        let initialCustomDir: URL? = {
            guard let value = settings.customModelsDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty
            else { return nil }
            let candidate = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
            return LocalModelImporter.isInsideAppBundle(candidate) ? nil : candidate
        }()
        let customBox = OSAllocatedUnfairLock(initialState: initialCustomDir)
        let linkedBox = OSAllocatedUnfairLock(initialState: exclusiveEnvModels ? [] : settings.linkedModelURLs)
        self.customDirectoryBox = customBox
        self.linkedURLsBox = linkedBox

        let piper = PiperEngine(
            piperExecutableURL: piperExecutableURL,
            modelsDirectories: effectiveModelsDirectories,
            linkedModelURLsProvider: { linkedBox.withLock { $0 } },
            customModelsDirectoryProvider: { customBox.withLock { $0 } },
            includeDevWorkspaceFallback: effectiveWorkspaceFallback,
            includeLinkedModelsWhenOverridden: includeLinkedWhenOverridden
        )
        self.piperEngine = piper
        self.registry = EngineRegistry(engines: [piper, KokoroEnginePlaceholder()])

        let coordinator = PlaybackCoordinator(registry: self.registry, userDefaults: userDefaults)
        if userDefaults.object(forKey: "selectedEngineID") == nil {
            coordinator.selectedEngineID = settings.defaultEngineID
        }
        if userDefaults.object(forKey: "selectedVoiceID") == nil {
            coordinator.selectedVoiceID = settings.defaultVoiceID
        }
        if userDefaults.object(forKey: "speed") == nil {
            coordinator.speed = settings.defaultSpeed
        }
        if userDefaults.object(forKey: "autoResumeOnOutputChange") == nil {
            coordinator.autoResumeOnOutputChange = settings.autoResumeOnOutputChange
        }
        self.coordinator = coordinator

        let managedDir = effectiveModelsDirectories?.first ?? envModelsURL ?? settings.effectiveModelsDirectory
        let extraDirs = effectiveModelsDirectories.map { Array($0.dropFirst()) } ?? []
        self.voiceManager = VoiceManager(
            modelsDirectory: managedDir,
            additionalSearchDirectories: {
                if !extraDirs.isEmpty { return extraDirs }
                if effectiveWorkspaceFallback,
                   ProcessInfo.processInfo.environment["LOCAL_TTS_NO_WORKSPACE_MODELS"] != "1",
                   let workspace = Bundle.main.object(forInfoDictionaryKey: "LocalTTSWorkspacePath") as? String,
                   !workspace.isEmpty {
                    return [URL(fileURLWithPath: workspace, isDirectory: true).appendingPathComponent("models/piper", isDirectory: true)]
                }
                return []
            },
            linkedModelURLs: { linkedBox.withLock { $0 } },
            catalog: catalog,
            transport: transport
        )
        self.huggingFaceResolver = HuggingFaceModelResolver(transport: transport)
        self.inboxChannel = BackgroundInboxChannel()
        self.statusBloop = StatusBloopController(playsAudio: playsBloopAudio)
        self.samplePlayer = SampleAudioPlayer()

        wireCallbacks()
        bindSettings()
        refreshModelsAndDiagnostics()
        reconcileInboxState()
    }

    private var isSpeechActive: Bool {
        switch coordinator.state {
        case .synthesizing, .playing, .paused: return true
        default: return false
        }
    }

    private func wireCallbacks() {
        coordinator.onBeforeSpeech = { [weak self] in
            self?.stopThinkingSignal()
        }
        coordinator.onBeforeAudioPlaybackStart = { [weak self] in
            self?.stopThinkingSignal()
        }
        statusBloop.onStateChanged = { [weak self] state in
            DispatchQueue.main.async { [weak self] in
                guard let self, !isShutdown else { return }
                isThinkingSignalActive = (state == .thinking)
            }
        }

        voiceManager.onVoicesChanged = { [weak self] in
            self?.refreshModelsAndDiagnostics()
        }

        voiceManager.onBeforeRemoveVoice = { [weak self] voiceID in
            guard let self else { return }
            if coordinator.selectedVoiceID == voiceID, isSpeechActive {
                coordinator.stop()
            }
        }

        voiceManager.onUnlinkExternalVoice = { [weak self] voiceID in
            guard let self else { return }
            let matching = settings.linkedModelPaths.filter {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).deletingPathExtension().lastPathComponent == voiceID
            }
            for path in matching {
                settings.removeLinkedModelPath(path)
            }
        }
    }

    private func bindSettings() {
        settings.$autoResumeOnOutputChange
            .dropFirst()
            .sink { [weak self] enabled in
                self?.coordinator.autoResumeOnOutputChange = enabled
            }
            .store(in: &subscriptions)

        settings.$customModelsDirectory
            .dropFirst()
            .sink { [weak self] value in
                guard let self else { return }
                let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let customURL: URL?
                if trimmed.isEmpty {
                    customURL = nil
                } else {
                    let candidate = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
                    customURL = LocalModelImporter.isInsideAppBundle(candidate) ? nil : candidate
                }
                customDirectoryBox.withLock { $0 = customURL }
                voiceManager.modelsDirectory = customURL ?? AppSettings.defaultManagedModelsDirectory
                refreshModelsAndDiagnostics()
            }
            .store(in: &subscriptions)

        settings.$linkedModelPaths
            .dropFirst()
            .sink { [weak self] paths in
                guard let self else { return }
                let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                refreshModelsAndDiagnostics(linkedURLs: urls)
            }
            .store(in: &subscriptions)

        settings.$statusBloopEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                if !enabled { self?.stopThinkingSignal() }
            }
            .store(in: &subscriptions)

        Publishers.CombineLatest3(
            settings.$backgroundInputEnabled,
            settings.$backgroundInboxPath,
            settings.$backgroundAutoDeleteProcessed
        )
        .dropFirst()
        .sink { [weak self] enabled, path, autoDelete in
            self?.reconcileInboxState(enabled: enabled, inboxPath: path, autoDelete: autoDelete)
        }
        .store(in: &subscriptions)
    }

    public func refreshModelsAndDiagnostics() {
        refreshModelsAndDiagnostics(linkedURLs: settings.linkedModelURLs)
    }

    private func refreshModelsAndDiagnostics(linkedURLs urls: [URL]) {
        linkedURLsBox.withLock { $0 = urls }
        coordinator.refreshEnginesAndVoices()
        voiceManager.refreshInstalledStates()
        modelDiagnostics = LocalModelImporter.scanDirectoryDiagnostics(at: voiceManager.modelsDirectory)
    }

    public func applyDefaultsToCoordinator() {
        coordinator.selectedEngineID = settings.defaultEngineID
        if coordinator.availableVoices.contains(where: { $0.id == settings.defaultVoiceID }) {
            coordinator.selectedVoiceID = settings.defaultVoiceID
        }
        coordinator.speed = settings.defaultSpeed
        coordinator.autoResumeOnOutputChange = settings.autoResumeOnOutputChange
    }

    // MARK: Local model linking & importing

    @discardableResult
    public func linkExistingLocalModel(at modelURL: URL, configURL: URL? = nil) throws -> ModelImportResult {
        let result = try LocalModelImporter.validateExistingLocalModel(modelURL: modelURL, configURL: configURL)
        settings.addLinkedModelPath(result.installedModelURL.path)
        let urls = settings.linkedModelURLs
        linkedURLsBox.withLock { $0 = urls }
        refreshModelsAndDiagnostics()
        coordinator.selectedVoiceID = result.voiceID
        return result
    }

    @discardableResult
    public func importLocalModel(
        at modelURL: URL,
        configURL: URL? = nil,
        modelCardURL: URL? = nil,
        overwrite: Bool = false
    ) throws -> ModelImportResult {
        let result = try LocalModelImporter.importModel(
            modelURL: modelURL,
            configURL: configURL,
            modelCardURL: modelCardURL,
            into: voiceManager.modelsDirectory,
            overwrite: overwrite
        )
        refreshModelsAndDiagnostics()
        coordinator.selectedVoiceID = result.voiceID
        return result
    }

    // MARK: Opt-in background inbox

    public func reconcileInboxState() {
        reconcileInboxState(
            enabled: settings.backgroundInputEnabled,
            inboxPath: settings.backgroundInboxPath,
            autoDelete: settings.backgroundAutoDeleteProcessed
        )
    }

    private func reconcileInboxState(enabled: Bool, inboxPath: String, autoDelete: Bool) {
        guard !isShutdown else { return }
        let expandedPath = URL(fileURLWithPath: (inboxPath as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL.path
        let desired = InboxConfig(enabled: enabled, expandedPath: expandedPath, autoDelete: autoDelete)
        if activeInboxConfig == desired && isInboxActive == enabled {
            return
        }

        inboxGeneration &+= 1
        let gen = inboxGeneration

        guard enabled else {
            inboxChannel.stop()
            activeInboxConfig = desired
            isInboxActive = false
            inboxErrorMessage = nil
            return
        }

        let inboxURL = URL(fileURLWithPath: expandedPath, isDirectory: true)
        do {
            try inboxChannel.start(
                directoryURL: inboxURL,
                autoDelete: autoDelete,
                onError: { [weak self] message in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !isShutdown, inboxGeneration == gen else { return }
                        inboxErrorMessage = message
                    }
                },
                onCommand: { [weak self] command in
                    DispatchQueue.main.async { [weak self] in
                        self?.handleInboxCommand(command, generation: gen)
                    }
                }
            )
            activeInboxConfig = desired
            isInboxActive = true
            inboxErrorMessage = nil
        } catch {
            activeInboxConfig = nil
            isInboxActive = false
            inboxErrorMessage = error.localizedDescription
        }
    }

    private func handleInboxCommand(_ command: InboxCommand, generation: UInt64) {
        guard !isShutdown, isInboxActive, inboxGeneration == generation else { return }
        switch command {
        case let .speak(text, speedOverride, voiceIDOverride, interrupt):
            let shouldInterrupt = interrupt ?? (settings.backgroundQueueMode == .interruptCurrent)
            coordinator.speakExternal(
                text,
                speedOverride: speedOverride,
                voiceIDOverride: voiceIDOverride,
                interrupt: shouldInterrupt,
                sourceLabel: "Background Inbox"
            )
        case let .status(thinking):
            setThinkingSignal(thinking)
        }
    }

    // MARK: Explicit thinking-status bloop

    public func setThinkingSignal(_ active: Bool) {
        let effective = active && settings.statusBloopEnabled && !isShutdown && !isSpeechActive
        statusBloop.setThinkingSignal(
            effective,
            enabled: settings.statusBloopEnabled,
            intervalSeconds: settings.statusBloopIntervalSeconds,
            volume: settings.statusBloopVolume
        )
        isThinkingSignalActive = statusBloop.isThinkingActive
    }

    public func stopThinkingSignal() {
        statusBloop.stopBeforeSpeech()
        isThinkingSignalActive = false
    }

    public func toggleThinkingSignal() {
        setThinkingSignal(!isThinkingSignalActive)
    }

    public func previewStatusBloop() {
        guard settings.statusBloopEnabled, !isShutdown, !isSpeechActive else { return }
        statusBloop.previewOnce(volume: settings.statusBloopVolume)
    }

    // MARK: Shutdown

    public func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        inboxGeneration &+= 1
        activeInboxConfig = nil
        inboxChannel.stop()
        isInboxActive = false
        stopThinkingSignal()
        samplePlayer.stop()
        voiceManager.cancelAllDownloads()
        coordinator.shutdown()
    }
}
