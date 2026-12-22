import Foundation

/// One downloadable (or resolved) voice. Pure data; building one never touches the network.
public struct CatalogVoiceEntry: Sendable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let languageCode: String
    public let languageLabel: String
    public let styleSummary: String
    public let quality: String
    public let sampleRate: Double
    public let approximateSizeBytes: Int64
    public let sourceLabel: String
    public let licenseName: String
    public let licenseSummary: String
    public let lineageSummary: String
    public let attributionNote: String?
    public let modelURL: URL
    public let configURL: URL
    public let modelCardURL: URL
    public let sampleAudioURL: URL?
    public let samplePhrase: String
    public let isDefaultRecommended: Bool

    public init(
        id: String,
        displayName: String,
        languageCode: String,
        languageLabel: String,
        styleSummary: String,
        quality: String,
        sampleRate: Double,
        approximateSizeBytes: Int64,
        sourceLabel: String,
        licenseName: String,
        licenseSummary: String,
        lineageSummary: String,
        attributionNote: String?,
        modelURL: URL,
        configURL: URL,
        modelCardURL: URL,
        sampleAudioURL: URL?,
        samplePhrase: String,
        isDefaultRecommended: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.languageCode = languageCode
        self.languageLabel = languageLabel
        self.styleSummary = styleSummary
        self.quality = quality
        self.sampleRate = sampleRate
        self.approximateSizeBytes = approximateSizeBytes
        self.sourceLabel = sourceLabel
        self.licenseName = licenseName
        self.licenseSummary = licenseSummary
        self.lineageSummary = lineageSummary
        self.attributionNote = attributionNote
        self.modelURL = modelURL
        self.configURL = configURL
        self.modelCardURL = modelCardURL
        self.sampleAudioURL = sampleAudioURL
        self.samplePhrase = samplePhrase
        self.isDefaultRecommended = isDefaultRecommended
    }

    /// Upstream Hugging Face folder page (`/tree/<revision>/<folder>`) for this voice.
    public var browseFolderURL: URL {
        guard let replaced = Self.replacingResolveSegment(in: modelURL, with: "tree", dropFilename: true) else {
            return HuggingFaceDiscoveryLinks.piperVoicesEnglishURL
        }
        return replaced
    }

    /// Upstream Hugging Face file page (`/blob/<revision>/.../<voice>.onnx`) for this voice.
    public var blobPageURL: URL {
        Self.replacingResolveSegment(in: modelURL, with: "blob", dropFilename: false) ?? modelURL
    }

    private static func replacingResolveSegment(in url: URL, with replacement: String, dropFilename: Bool) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let resolveIndex = segments.firstIndex(of: "resolve") else { return nil }
        segments[resolveIndex] = replacement
        if dropFilename, segments.count > resolveIndex + 1 {
            segments.removeLast()
        }
        components.path = "/" + segments.joined(separator: "/")
        return components.url
    }
}

/// Offline discovery URLs and pre-populated common Piper voice link presets.
/// Selecting a preset only fills the link field; no network request runs until the user asks.
public enum HuggingFaceDiscoveryLinks {
    public static let piperVoicesEnglishURL = URL(string: "https://huggingface.co/rhasspy/piper-voices/tree/main/en")!
    public static let piperVoicesRepoURL = URL(string: "https://huggingface.co/rhasspy/piper-voices/tree/main")!
    public static let huggingFacePiperSearchURL = URL(string: "https://huggingface.co/models?search=piper")!

    public struct CommonVoicePreset: Sendable, Hashable, Identifiable {
        public let id: String
        public let voiceID: String
        public let title: String
        public let subtitle: String
        public let url: URL

        public init(id: String, voiceID: String, title: String, subtitle: String, url: URL) {
            self.id = id
            self.voiceID = voiceID
            self.title = title
            self.subtitle = subtitle
            self.url = url
        }
    }

    public static let commonVoicePresets: [CommonVoicePreset] = CuratedVoiceCatalog.allVoices.map { entry in
        CommonVoicePreset(
            id: entry.id,
            voiceID: entry.id,
            title: "\(entry.displayName) — \(entry.licenseName) · \(CuratedVoiceCatalog.formattedSize(entry.approximateSizeBytes))",
            subtitle: entry.styleSummary,
            url: entry.blobPageURL
        )
    }
}

/// A 100% offline, static list of English Piper voices whose upstream documentation
/// (`OHF-Voice/piper1-gpl` → `docs/COMMERCIAL_USE.md`) lists them as usable commercially.
/// Nothing here touches the network; URLs are only fetched after an explicit user action.
public enum CuratedVoiceCatalog {
    public static func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public static let defaultVoiceID = "en_US-ljspeech-medium"
    public static let pinnedRevision = "496a42ec36e99a5b544de784a102fbbb35b9967d"

    private static let samplePhrase = "The quick brown fox jumps over the lazy dog. This is how your selected voice sounds."
    private static let hifiAttribution =
        "Fine-tuned from a model trained on the Hi-Fi TTS dataset, speaker 92 (reader Cori Samuel, audio from LibriVox), "
        + "which is licensed CC BY 4.0. Credit Hi-Fi TTS (NVIDIA) and Cori Samuel when you redistribute audio or the model."

    private static func hfURL(_ string: String) -> URL {
        guard let url = URL(string: string) else { preconditionFailure("Invalid catalog URL: \(string)") }
        return url
    }

    /// Builds a catalog entry using the official `rhasspy/piper-voices` Hugging Face folder layout.
    private static func piper(
        locale: String,
        name: String,
        quality: String,
        displayName: String,
        languageLabel: String,
        style: String,
        size: Int64,
        source: String,
        license: String,
        licenseSummary: String,
        lineage: String,
        attribution: String? = nil,
        recommended: Bool = false
    ) -> CatalogVoiceEntry {
        let family = locale.split(separator: "_").first.map(String.init) ?? locale
        let voiceID = "\(locale)-\(name)-\(quality)"
        let folder = "https://huggingface.co/rhasspy/piper-voices/resolve/\(pinnedRevision)/\(family)/\(locale)/\(name)/\(quality)"
        return CatalogVoiceEntry(
            id: voiceID,
            displayName: displayName,
            languageCode: locale,
            languageLabel: languageLabel,
            styleSummary: style,
            quality: quality,
            sampleRate: 22_050,
            approximateSizeBytes: size,
            sourceLabel: source,
            licenseName: license,
            licenseSummary: licenseSummary,
            lineageSummary: lineage,
            attributionNote: attribution,
            modelURL: hfURL("\(folder)/\(voiceID).onnx"),
            configURL: hfURL("\(folder)/\(voiceID).onnx.json"),
            modelCardURL: hfURL("\(folder)/MODEL_CARD"),
            sampleAudioURL: hfURL("\(folder)/samples/speaker_0.mp3"),
            samplePhrase: samplePhrase,
            isDefaultRecommended: recommended
        )
    }

    /// Ten English Piper voices documented as commercially usable. Excludes every voice trained on or
    /// fine-tuned from Blizzard-derived (`lessac`, `ryan`) data and every non-commercial dataset.
    public static let allVoices: [CatalogVoiceEntry] = [
        piper(
            locale: "en_US", name: "ljspeech", quality: "medium",
            displayName: "LJ Speech (Medium)", languageLabel: "English (US)",
            style: "Clear, neutral US English reader. Recommended starting voice.",
            size: 63_531_379,
            source: "LJ Speech dataset (Keith Ito), via rhasspy/piper-voices on Hugging Face",
            license: "Public Domain",
            licenseSummary: "The LJ Speech dataset is dedicated to the public domain. No attribution is required.",
            lineage: "Trained from scratch on LJ Speech. No fine-tune base model.",
            recommended: true),
        piper(
            locale: "en_US", name: "joe", quality: "medium",
            displayName: "Joe (Medium)", languageLabel: "English (US)",
            style: "Natural US English male voice.",
            size: 63_221_984,
            source: "OHF-Voice voice-datasets (Joe), via rhasspy/piper-voices on Hugging Face",
            license: "CC0 1.0",
            licenseSummary: "CC0 public-domain dedication. No attribution is required.",
            lineage: "Fine-tuned from the CC0 `rdh` voice."),
        piper(
            locale: "en_US", name: "sam", quality: "medium",
            displayName: "Sam (Medium)", languageLabel: "English (US)",
            style: "Non-binary US English voice.",
            size: 63_221_984,
            source: "Sam Accenture Non-Binary Voice dataset, via rhasspy/piper-voices on Hugging Face",
            license: "Apache-2.0",
            licenseSummary: "Apache License 2.0. Keep the license notice and any required attribution when you redistribute.",
            lineage: "Fine-tuned from the CC0 `rdh` voice."),
        piper(
            locale: "en_US", name: "norman", quality: "medium",
            displayName: "Norman (Medium)", languageLabel: "English (US)",
            style: "Warm US English male audiobook-style reader.",
            size: 63_531_379,
            source: "LibriVox recordings, via rhasspy/piper-voices on Hugging Face",
            license: "Public Domain",
            licenseSummary: "LibriVox recordings are dedicated to the public domain.",
            lineage: "Trained from scratch on LibriVox audio. No fine-tune base model."),
        piper(
            locale: "en_US", name: "kristin", quality: "medium",
            displayName: "Kristin (Medium)", languageLabel: "English (US)",
            style: "Clear US English female audiobook-style reader.",
            size: 63_531_379,
            source: "LibriVox recordings, via rhasspy/piper-voices on Hugging Face",
            license: "Public Domain",
            licenseSummary: "LibriVox recordings are dedicated to the public domain.",
            lineage: "Trained from scratch on LibriVox audio. No fine-tune base model."),
        piper(
            locale: "en_US", name: "john", quality: "medium",
            displayName: "John (Medium)", languageLabel: "English (US)",
            style: "US English male audiobook-style reader.",
            size: 63_531_379,
            source: "LibriVox recordings, via rhasspy/piper-voices on Hugging Face",
            license: "Public Domain",
            licenseSummary: "LibriVox recordings are dedicated to the public domain.",
            lineage: "Fine-tuned from the Public Domain `kristin` voice."),
        piper(
            locale: "en_US", name: "mike", quality: "medium",
            displayName: "Mike (Medium)", languageLabel: "English (US)",
            style: "Natural US English male voice.",
            size: 63_221_984,
            source: "OHF-Voice voice-datasets (Mike), via rhasspy/piper-voices on Hugging Face",
            license: "CC0 1.0",
            licenseSummary: "CC0 public-domain dedication. No attribution is required.",
            lineage: "Fine-tuned from the CC0 `rdh` voice."),
        piper(
            locale: "en_US", name: "kathleen", quality: "medium",
            displayName: "Kathleen (Medium)", languageLabel: "English (US)",
            style: "Friendly US English female voice.",
            size: 63_221_984,
            source: "Kathleen dataset, via rhasspy/piper-voices on Hugging Face",
            license: "CC0 1.0 (dataset); fine-tune base is CC BY 4.0",
            licenseSummary: "The Kathleen dataset is CC0. The base model it was fine-tuned from is CC BY 4.0, so attribution applies.",
            lineage: "Fine-tuned from `hifi_tts_92` (Hi-Fi TTS, CC BY 4.0).",
            attribution: hifiAttribution),
        piper(
            locale: "en_US", name: "ljspeech", quality: "high",
            displayName: "LJ Speech (High)", languageLabel: "English (US)",
            style: "Higher-fidelity LJ Speech voice. Larger download, slower synthesis.",
            size: 114_199_011,
            source: "LJ Speech dataset (Keith Ito), via rhasspy/piper-voices on Hugging Face",
            license: "Public Domain",
            licenseSummary: "The LJ Speech dataset is dedicated to the public domain. No attribution is required.",
            lineage: "Trained from scratch on LJ Speech. No fine-tune base model."),
        piper(
            locale: "en_GB", name: "cori", quality: "medium",
            displayName: "Cori (Medium)", languageLabel: "English (UK)",
            style: "British English female audiobook-style reader.",
            size: 63_221_984,
            source: "Hi-Fi TTS dataset, reader 92 (Cori Samuel), via rhasspy/piper-voices on Hugging Face",
            license: "CC BY 4.0",
            licenseSummary: "Creative Commons Attribution 4.0. Commercial use is allowed with attribution.",
            lineage: "Fine-tuned from `hifi_tts_92` (Hi-Fi TTS, CC BY 4.0).",
            attribution: hifiAttribution),
    ]
}

/// Plain-language disclosure copy shown by the UI. The wording is deliberately conservative:
/// it never claims that clicking a checkbox settles anyone's legal position.
public enum ModelDisclosureCopy {
    public static let firstStartTitle = "Voice models are separate from LocalTTS"

    public static let firstStartBody =
        "LocalTTS is a local interface for text-to-speech. It does not bundle voice models. "
        + "You choose and obtain any model separately from its upstream source, or select a model file already on your Mac, "
        + "and you use it under that model's own license terms and dataset lineage. "
        + "Everything LocalTTS does with a model happens on this Mac. LocalTTS only contacts a model host "
        + "when you explicitly start a download, inspect a link, or play an online sample."

    public static let acknowledgmentCheckboxTitle =
        "I understand that this voice is downloaded separately from its upstream source and that its own license and dataset terms apply."

    public static let preDownloadReminder =
        "This voice comes from its upstream source, not from LocalTTS. Review the license, dataset lineage, and any attribution "
        + "requirement shown for it before you download it. Only you can decide whether your intended use is allowed."

    public static let noModelBannerText =
        "No voice model is installed. Download one from the voice list, link an existing .onnx model on your Mac, or follow the manual steps."

    public static let legalDisclaimerShort =
        "LocalTTS does not bundle voice models. Acknowledging this notice does not resolve, transfer, or waive any developer or "
        + "distributor legal obligations, and it is not legal advice."
}
