import Combine
import Foundation

/// How a deliberately-sent background inbox `speak` command interacts with speech that is already playing.
public enum BackgroundQueueMode: String, Sendable, CaseIterable {
    case interruptCurrent
    case queueAfterCurrent

    public var displayName: String {
        switch self {
        case .interruptCurrent: return "Interrupt current speech"
        case .queueAfterCurrent: return "Queue after current speech"
        }
    }
}

/// User-editable, persisted preferences. Every value lives in the injected `UserDefaults`,
/// so tests can use an isolated suite and never touch the real preferences domain.
@MainActor
public final class AppSettings: ObservableObject {
    /// Also reachable as `AppSettings.BackgroundQueueMode`.
    public typealias BackgroundQueueMode = LocalTTSCore.BackgroundQueueMode

    // MARK: Static defaults

    public nonisolated static let defaultEngineIDValue = "piper"
    public nonisolated static let defaultVoiceIDValue = "en_US-ljspeech-medium"
    public nonisolated static let speedRange: ClosedRange<Double> = 0.5 ... 2.0
    public nonisolated static let bloopIntervalRange: ClosedRange<Double> = 1.5 ... 8.0
    public nonisolated static let bloopVolumeRange: ClosedRange<Double> = 0.05 ... 0.5

    private nonisolated static var applicationSupportLocalTTS: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("LocalTTS", isDirectory: true)
    }

    /// `~/Library/Application Support/LocalTTS/inbox`
    public nonisolated static let defaultInboxDirectory: URL =
        applicationSupportLocalTTS.appendingPathComponent("inbox", isDirectory: true)

    /// `~/Library/Application Support/LocalTTS/models/piper`. Always outside the `.app` bundle and the repo.
    public nonisolated static let defaultManagedModelsDirectory: URL =
        applicationSupportLocalTTS
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("piper", isDirectory: true)

    // MARK: Keys

    private enum Key {
        static let prefix = "LocalTTS.settings."
        static let defaultEngineID = prefix + "defaultEngineID"
        static let defaultVoiceID = prefix + "defaultVoiceID"
        static let defaultSpeed = prefix + "defaultSpeed"
        static let highlightReadingPosition = prefix + "highlightReadingPosition"
        static let autoResumeOnOutputChange = prefix + "autoResumeOnOutputChange"
        static let customModelsDirectory = prefix + "customModelsDirectory"
        static let linkedModelPaths = prefix + "linkedModelPaths"
        static let hasAcknowledgedSeparateModels = prefix + "hasAcknowledgedSeparateModels"
        static let hasCompletedOnboarding = prefix + "hasCompletedOnboarding"
        static let hasDismissedAgentGuide = prefix + "hasDismissedAgentGuide"
        static let backgroundInputEnabled = prefix + "backgroundInputEnabled"
        static let backgroundInboxPath = prefix + "backgroundInboxPath"
        static let backgroundQueueMode = prefix + "backgroundQueueMode"
        static let backgroundAutoDeleteProcessed = prefix + "backgroundAutoDeleteProcessed"
        static let statusBloopEnabled = prefix + "statusBloopEnabled"
        static let statusBloopIntervalSeconds = prefix + "statusBloopIntervalSeconds"
        static let statusBloopVolume = prefix + "statusBloopVolume"
    }

    private let defaults: UserDefaults

    // MARK: Published, persisted settings

    @Published public var defaultEngineID: String {
        didSet { defaults.set(defaultEngineID, forKey: Key.defaultEngineID) }
    }

    @Published public var defaultVoiceID: String {
        didSet { defaults.set(defaultVoiceID, forKey: Key.defaultVoiceID) }
    }

    /// Clamped to `0.5...2.0`.
    @Published public var defaultSpeed: Double {
        didSet {
            let clamped = Self.clamp(defaultSpeed, Self.speedRange, fallback: 1.0)
            if clamped != defaultSpeed { defaultSpeed = clamped }
            defaults.set(clamped, forKey: Key.defaultSpeed)
        }
    }

    @Published public var highlightReadingPosition: Bool {
        didSet { defaults.set(highlightReadingPosition, forKey: Key.highlightReadingPosition) }
    }

    @Published public var autoResumeOnOutputChange: Bool {
        didSet { defaults.set(autoResumeOnOutputChange, forKey: Key.autoResumeOnOutputChange) }
    }

    /// `nil` means "use `defaultManagedModelsDirectory`". Paths inside a `.app` bundle are rejected.
    @Published public var customModelsDirectory: String? {
        didSet {
            if let value = customModelsDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                let candidate = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
                if LocalModelImporter.isInsideAppBundle(candidate) {
                    customModelsDirectory = nil
                    return
                }
                defaults.set(value, forKey: Key.customModelsDirectory)
            } else {
                defaults.removeObject(forKey: Key.customModelsDirectory)
            }
        }
    }

    /// Existing local `.onnx` files the user selected outside the managed folder. They are linked in place, never copied.
    @Published public var linkedModelPaths: [String] {
        didSet { defaults.set(linkedModelPaths, forKey: Key.linkedModelPaths) }
    }

    @Published public var hasAcknowledgedSeparateModels: Bool {
        didSet { defaults.set(hasAcknowledgedSeparateModels, forKey: Key.hasAcknowledgedSeparateModels) }
    }

    @Published public var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }

    @Published public var hasDismissedAgentGuide: Bool {
        didSet { defaults.set(hasDismissedAgentGuide, forKey: Key.hasDismissedAgentGuide) }
    }

    /// Opt-in. The inbox is never watched unless this is `true`.
    @Published public var backgroundInputEnabled: Bool {
        didSet { defaults.set(backgroundInputEnabled, forKey: Key.backgroundInputEnabled) }
    }

    @Published public var backgroundInboxPath: String {
        didSet { defaults.set(backgroundInboxPath, forKey: Key.backgroundInboxPath) }
    }

    @Published public var backgroundQueueMode: BackgroundQueueMode {
        didSet { defaults.set(backgroundQueueMode.rawValue, forKey: Key.backgroundQueueMode) }
    }

    @Published public var backgroundAutoDeleteProcessed: Bool {
        didSet { defaults.set(backgroundAutoDeleteProcessed, forKey: Key.backgroundAutoDeleteProcessed) }
    }

    /// Master switch for the thinking bloop. Even when `true`, nothing sounds without an affirmative thinking signal.
    @Published public var statusBloopEnabled: Bool {
        didSet { defaults.set(statusBloopEnabled, forKey: Key.statusBloopEnabled) }
    }

    /// Clamped to `1.5...8.0`.
    @Published public var statusBloopIntervalSeconds: Double {
        didSet {
            let clamped = Self.clamp(statusBloopIntervalSeconds, Self.bloopIntervalRange, fallback: 2.5)
            if clamped != statusBloopIntervalSeconds { statusBloopIntervalSeconds = clamped }
            defaults.set(clamped, forKey: Key.statusBloopIntervalSeconds)
        }
    }

    /// Clamped to `0.05...0.5`.
    @Published public var statusBloopVolume: Double {
        didSet {
            let clamped = Self.clamp(statusBloopVolume, Self.bloopVolumeRange, fallback: 0.18)
            if clamped != statusBloopVolume { statusBloopVolume = clamped }
            defaults.set(clamped, forKey: Key.statusBloopVolume)
        }
    }

    // MARK: Init

    public init(userDefaults: UserDefaults = .standard) {
        defaults = userDefaults

        defaultEngineID = userDefaults.string(forKey: Key.defaultEngineID) ?? Self.defaultEngineIDValue
        defaultVoiceID = userDefaults.string(forKey: Key.defaultVoiceID) ?? Self.defaultVoiceIDValue
        defaultSpeed = Self.clamp(
            (userDefaults.object(forKey: Key.defaultSpeed) as? Double) ?? 1.0, Self.speedRange, fallback: 1.0)
        highlightReadingPosition = Self.bool(userDefaults, Key.highlightReadingPosition, true)
        autoResumeOnOutputChange = Self.bool(userDefaults, Key.autoResumeOnOutputChange, true)
        customModelsDirectory = userDefaults.string(forKey: Key.customModelsDirectory)
        linkedModelPaths = userDefaults.stringArray(forKey: Key.linkedModelPaths) ?? []
        hasAcknowledgedSeparateModels = Self.bool(userDefaults, Key.hasAcknowledgedSeparateModels, false)
        hasCompletedOnboarding = Self.bool(userDefaults, Key.hasCompletedOnboarding, false)
        hasDismissedAgentGuide = Self.bool(userDefaults, Key.hasDismissedAgentGuide, false)
        backgroundInputEnabled = Self.bool(userDefaults, Key.backgroundInputEnabled, false)
        backgroundInboxPath = userDefaults.string(forKey: Key.backgroundInboxPath) ?? Self.defaultInboxDirectory.path
        backgroundQueueMode = userDefaults.string(forKey: Key.backgroundQueueMode)
            .flatMap(BackgroundQueueMode.init(rawValue:)) ?? .interruptCurrent
        backgroundAutoDeleteProcessed = Self.bool(userDefaults, Key.backgroundAutoDeleteProcessed, true)
        statusBloopEnabled = Self.bool(userDefaults, Key.statusBloopEnabled, true)
        statusBloopIntervalSeconds = Self.clamp(
            (userDefaults.object(forKey: Key.statusBloopIntervalSeconds) as? Double) ?? 2.5,
            Self.bloopIntervalRange, fallback: 2.5)
        statusBloopVolume = Self.clamp(
            (userDefaults.object(forKey: Key.statusBloopVolume) as? Double) ?? 0.18,
            Self.bloopVolumeRange, fallback: 0.18)
    }

    // MARK: Derived locations

    /// The managed models directory in effect: the custom one if set (and outside any `.app` bundle), otherwise `defaultManagedModelsDirectory`.
    public var effectiveModelsDirectory: URL {
        if let custom = customModelsDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let candidate = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            if !LocalModelImporter.isInsideAppBundle(candidate) {
                return candidate
            }
        }
        return Self.defaultManagedModelsDirectory
    }

    public var backgroundInboxURL: URL {
        URL(fileURLWithPath: (backgroundInboxPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public var linkedModelURLs: [URL] {
        linkedModelPaths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }

    // MARK: Mutations

    public func addLinkedModelPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = Self.normalize(trimmed)
        guard !linkedModelPaths.contains(where: { Self.normalize($0) == normalized }) else { return }
        linkedModelPaths.append(trimmed)
    }

    public func removeLinkedModelPath(_ path: String) {
        let normalized = Self.normalize(path)
        linkedModelPaths.removeAll { Self.normalize($0) == normalized }
    }

    public func resetToDefaults() {
        defaultEngineID = Self.defaultEngineIDValue
        defaultVoiceID = Self.defaultVoiceIDValue
        defaultSpeed = 1.0
        highlightReadingPosition = true
        autoResumeOnOutputChange = true
        customModelsDirectory = nil
        linkedModelPaths = []
        hasAcknowledgedSeparateModels = false
        hasCompletedOnboarding = false
        hasDismissedAgentGuide = false
        backgroundInputEnabled = false
        backgroundInboxPath = Self.defaultInboxDirectory.path
        backgroundQueueMode = .interruptCurrent
        backgroundAutoDeleteProcessed = true
        statusBloopEnabled = true
        statusBloopIntervalSeconds = 2.5
        statusBloopVolume = 0.18
    }

    // MARK: Helpers

    private nonisolated static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private nonisolated static func bool(_ defaults: UserDefaults, _ key: String, _ fallback: Bool) -> Bool {
        (defaults.object(forKey: key) as? Bool) ?? fallback
    }

    private nonisolated static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }
}
