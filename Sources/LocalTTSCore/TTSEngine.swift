import Foundation

public struct TTSEngineDescriptor: Sendable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let licenseSummary: String
    public let isAvailable: Bool
    public let statusNote: String

    public init(id: String, displayName: String, licenseSummary: String, isAvailable: Bool, statusNote: String) {
        self.id = id
        self.displayName = displayName
        self.licenseSummary = licenseSummary
        self.isAvailable = isAvailable
        self.statusNote = statusNote
    }
}

public struct TTSVoice: Sendable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let engineID: String
    public let language: String
    public let quality: String
    public let sampleRate: Double
    public let modelPath: URL
    public let configPath: URL
    public let licenseSummary: String

    public init(id: String, displayName: String, engineID: String, language: String, quality: String,
                sampleRate: Double, modelPath: URL, configPath: URL, licenseSummary: String) {
        self.id = id
        self.displayName = displayName
        self.engineID = engineID
        self.language = language
        self.quality = quality
        self.sampleRate = sampleRate
        self.modelPath = modelPath
        self.configPath = configPath
        self.licenseSummary = licenseSummary
    }
}

public struct SynthesisRequest: Sendable {
    public let text: String
    public let voice: TTSVoice
    public let speed: Double
    public let sentenceSilence: Double

    public init(text: String, voice: TTSVoice, speed: Double, sentenceSilence: Double = 0.2) {
        self.text = text
        self.voice = voice
        self.speed = Self.clampSpeed(speed)
        self.sentenceSilence = sentenceSilence
    }

    public static func clampSpeed(_ speed: Double) -> Double {
        speed.isNaN ? 1 : min(max(speed, 0.5), 2)
    }
}

public struct SpeechSegment: Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let utf16Range: NSRange

    public init(id: Int, text: String, utf16Range: NSRange) {
        self.id = id
        self.text = text
        self.utf16Range = utf16Range
    }
}

public enum ErrorRecoveryAction: String, Sendable, Equatable {
    case openVoices
    case openModelSetup
    case openSettings
    case retryPlayback
    case reloadVoices
}

public struct ActionableError: Sendable, Equatable {
    public let title: String
    public let message: String
    public let recoverySuggestion: String
    public let actionTitle: String?
    public let action: ErrorRecoveryAction?

    public init(title: String, message: String, recoverySuggestion: String,
                actionTitle: String? = nil, action: ErrorRecoveryAction? = nil) {
        self.title = title
        self.message = message
        self.recoverySuggestion = recoverySuggestion
        self.actionTitle = actionTitle
        self.action = action
    }
}

public struct AudioStreamFormat: Sendable, Equatable {
    public let sampleRate: Double
    public let channels: UInt32
    public let bytesPerSample: Int

    public init(sampleRate: Double, channels: UInt32, bytesPerSample: Int = 2) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bytesPerSample = bytesPerSample
    }
}

public struct TTSAudioChunk: Sendable {
    public let pcmData: Data
    public let format: AudioStreamFormat
    public let isFinal: Bool

    public init(pcmData: Data, format: AudioStreamFormat, isFinal: Bool) {
        self.pcmData = pcmData
        self.format = format
        self.isFinal = isFinal
    }
}

public struct SynthesisMetrics: Sendable {
    public let timeToFirstAudioMs: Double
    public let totalSynthesisMs: Double
    public let audioDurationSeconds: Double
    public let realTimeFactor: Double
    public let byteCount: Int
    public let piperPID: Int32?

    public init(timeToFirstAudioMs: Double, totalSynthesisMs: Double, audioDurationSeconds: Double,
                realTimeFactor: Double, byteCount: Int, piperPID: Int32?) {
        self.timeToFirstAudioMs = timeToFirstAudioMs
        self.totalSynthesisMs = totalSynthesisMs
        self.audioDurationSeconds = audioDurationSeconds
        self.realTimeFactor = realTimeFactor
        self.byteCount = byteCount
        self.piperPID = piperPID
    }
}

public enum TTSEngineError: LocalizedError, Sendable {
    case engineUnavailable(String)
    case voiceNotFound(String)
    case emptyInput
    case processLaunchFailed(String)
    case synthesisFailed(exitCode: Int32, stderr: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .engineUnavailable(let detail): detail
        case .voiceNotFound(let id): "The model or configuration for \(id) could not be found."
        case .emptyInput: "Enter some text to play."
        case .processLaunchFailed(let detail): "Could not launch Piper. \(detail)"
        case .synthesisFailed(let code, let detail):
            detail.isEmpty ? "Piper exited with status \(code)." : "Piper exited with status \(code). \(detail)"
        case .cancelled: "Synthesis was cancelled."
        }
    }
}

public protocol TTSEngine: Sendable {
    var descriptor: TTSEngineDescriptor { get }
    func availableVoices() -> [TTSVoice]
    func synthesizeStream(_ request: SynthesisRequest) -> AsyncThrowingStream<TTSAudioChunk, Error>
}
