import Foundation

// MARK: - Result

public struct ResolvedHuggingFaceModel: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let repoID: String
    public let revision: String
    public let sourceURL: URL
    public let modelURL: URL
    public let configURL: URL
    public let modelCardURL: URL
    public let sizeBytes: Int64?
    public let sampleRate: Double
    public let phonemeType: String
    public let licenseName: String
    public let licenseDetails: String
    public let lineageSummary: String?
    public let warnings: [String]

    public init(
        id: String,
        displayName: String,
        repoID: String,
        revision: String,
        sourceURL: URL,
        modelURL: URL,
        configURL: URL,
        modelCardURL: URL,
        sizeBytes: Int64?,
        sampleRate: Double,
        phonemeType: String,
        licenseName: String,
        licenseDetails: String,
        lineageSummary: String?,
        warnings: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.repoID = repoID
        self.revision = revision
        self.sourceURL = sourceURL
        self.modelURL = modelURL
        self.configURL = configURL
        self.modelCardURL = modelCardURL
        self.sizeBytes = sizeBytes
        self.sampleRate = sampleRate
        self.phonemeType = phonemeType
        self.licenseName = licenseName
        self.licenseDetails = licenseDetails
        self.lineageSummary = lineageSummary
        self.warnings = warnings
    }

    public func toCatalogEntry() -> CatalogVoiceEntry {
        let parts = id.split(separator: "-").map(String.init)
        let localeCandidate = parts.first ?? ""
        let isLocale = localeCandidate.range(of: "^[a-z]{2,3}_[A-Z]{2}$", options: .regularExpression) != nil
        let languageCode = isLocale ? localeCandidate : "und"
        let languageLabel = isLocale
            ? (Locale(identifier: "en").localizedString(forIdentifier: localeCandidate) ?? localeCandidate)
            : "Unknown language"
        let knownQualities = ["x_low", "low", "medium", "high"]
        let quality = parts.last.flatMap { knownQualities.contains($0) ? $0 : nil } ?? "unknown"

        return CatalogVoiceEntry(
            id: id,
            displayName: displayName,
            languageCode: languageCode,
            languageLabel: languageLabel,
            styleSummary: "Added from a Hugging Face link.",
            quality: quality,
            sampleRate: sampleRate,
            approximateSizeBytes: sizeBytes ?? 0,
            sourceLabel: "Hugging Face: \(repoID) @ \(revision)",
            licenseName: licenseName,
            licenseSummary: licenseDetails,
            lineageSummary: lineageSummary ?? "Not stated in the model card.",
            attributionNote: nil,
            modelURL: modelURL,
            configURL: configURL,
            modelCardURL: modelCardURL,
            sampleAudioURL: nil,
            samplePhrase: "The quick brown fox jumps over the lazy dog.",
            isDefaultRecommended: false
        )
    }

    public func toProvenance() -> InstalledVoiceProvenance {
        InstalledVoiceProvenance(
            voiceID: id,
            sourceLabel: "Hugging Face: \(repoID)",
            repoID: repoID,
            revision: revision,
            sourceURL: sourceURL.absoluteString,
            modelURL: modelURL.absoluteString,
            licenseName: licenseName,
            licenseDetails: licenseDetails
        )
    }
}

// MARK: - Errors

public enum HuggingFaceResolveError: LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case unsupportedHost(String)
    case ambiguousRepository(candidates: [String])
    case noCompatibleModelFound(String)
    case missingConfigFile(expectedPath: String)
    case incompatibleModel(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(detail):
            return "That link is not a valid Hugging Face model link: \(detail)"
        case let .unsupportedHost(host):
            return "Only https://huggingface.co links are supported (got \(host))."
        case let .ambiguousRepository(candidates):
            let shown = candidates.prefix(10).joined(separator: "\n• ")
            return "This location contains more than one voice, so LocalTTS cannot tell which one you want:\n• \(shown)"
        case let .noCompatibleModelFound(detail):
            return "No compatible Piper voice was found. \(detail)"
        case let .missingConfigFile(path):
            return "The voice's config file was not found at \(path)."
        case let .incompatibleModel(detail):
            return "This voice is not compatible with LocalTTS: \(detail)"
        case let .networkError(detail):
            return "Could not reach Hugging Face: \(detail)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .invalidURL:
            return "Paste a link to a .onnx file, a voice folder, or a single-voice repository on huggingface.co."
        case .unsupportedHost:
            return "Open the model's page on huggingface.co and copy that address."
        case .ambiguousRepository:
            return "Open the specific voice's .onnx file page on Hugging Face and paste that link instead."
        case .noCompatibleModelFound:
            return "LocalTTS only supports Piper voices (a <voice>.onnx file with a <voice>.onnx.json config). PyTorch, safetensors, and other model formats are not supported."
        case .missingConfigFile:
            return "Choose a voice that publishes its .onnx.json config next to the .onnx file."
        case .incompatibleModel:
            return "Choose a Piper voice that uses the espeak phonemizer."
        case .networkError:
            return "Check your connection and try again. Nothing was downloaded."
        }
    }
}

// MARK: - Resolver

/// Inspects a Hugging Face link to find exactly one Piper voice. Resolving only ever reads small bounded metadata
/// from `huggingface.co` (JSON listings, the `.onnx.json` config, and the optional MODEL_CARD). It never follows
/// off-origin redirects during inspection, never fetches model weights, and never runs anything it reads.
public final class HuggingFaceModelResolver: Sendable {
    private let transport: any VoiceDownloadTransport
    private static let maxAPIMetadataBytes = 2 * 1024 * 1024

    public init(transport: any VoiceDownloadTransport = URLSessionVoiceDownloadTransport()) {
        self.transport = transport
    }

    // MARK: Parsing

    private enum Target {
        case file(path: String)
        case tree(path: String)
        case repoRoot
    }

    private struct ParsedLink {
        let owner: String
        let repo: String
        let revision: String
        let target: Target
        var repoID: String { "\(owner)/\(repo)" }

        func withRevision(_ newRevision: String) -> ParsedLink {
            ParsedLink(owner: owner, repo: repo, revision: newRevision, target: target)
        }
    }

    private static let identifierPattern = "^[A-Za-z0-9][A-Za-z0-9._-]*$"
    private static let commitSHAPattern = "^[0-9a-fA-F]{40}$"

    private static func isSafeIdentifier(_ value: String) -> Bool {
        !value.contains("..") && value.range(of: identifierPattern, options: .regularExpression) != nil
    }

    static func isCommitSHA(_ revision: String) -> Bool {
        revision.range(of: commitSHAPattern, options: .regularExpression) != nil
    }

    private static func parse(_ urlString: String) throws -> ParsedLink {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            throw HuggingFaceResolveError.invalidURL("the link could not be read")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw HuggingFaceResolveError.invalidURL("only https:// links are accepted")
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw HuggingFaceResolveError.invalidURL("the link has no host")
        }
        guard host == "huggingface.co" || host == "www.huggingface.co" else {
            throw HuggingFaceResolveError.unsupportedHost(host)
        }
        guard components.user == nil, components.password == nil else {
            throw HuggingFaceResolveError.invalidURL("links with embedded credentials are not accepted")
        }
        if let port = components.port, port != 443 {
            throw HuggingFaceResolveError.invalidURL("custom ports are not accepted")
        }
        if let items = components.queryItems, !items.isEmpty {
            let onlyDownloadFlag = items.count == 1 && items[0].name == "download" && items[0].value == "true"
            guard onlyDownloadFlag else {
                throw HuggingFaceResolveError.invalidURL("query parameters are not accepted")
            }
        }

        var encodedPath = components.percentEncodedPath
        if encodedPath.hasSuffix("/") { encodedPath.removeLast() }
        guard !encodedPath.contains("//"), !encodedPath.contains("\\") else {
            throw HuggingFaceResolveError.invalidURL("the path is not valid")
        }
        var segments: [String] = []
        for raw in encodedPath.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = String(raw).removingPercentEncoding,
                  decoded != ".", decoded != "..",
                  !decoded.contains("/"), !decoded.contains("\\"), !decoded.contains("\0"),
                  LocalModelImporter.isSafeFilename(decoded) || decoded == "MODEL_CARD"
            else {
                throw HuggingFaceResolveError.invalidURL("the path contains an unsafe segment")
            }
            segments.append(decoded)
        }
        guard segments.count >= 2, isSafeIdentifier(segments[0]), isSafeIdentifier(segments[1]) else {
            throw HuggingFaceResolveError.invalidURL("expected https://huggingface.co/<owner>/<repo>")
        }
        let owner = segments[0]
        let repo = segments[1]
        if segments.count == 2 {
            return ParsedLink(owner: owner, repo: repo, revision: "main", target: .repoRoot)
        }
        let kind = segments[2]
        switch kind {
        case "blob", "resolve":
            guard segments.count >= 5, isSafeIdentifier(segments[3]) else {
                throw HuggingFaceResolveError.invalidURL("expected a link to a file inside the repository")
            }
            var path = segments[4...].joined(separator: "/")
            if path.lowercased().hasSuffix(".onnx.json") { path = String(path.dropLast(".json".count)) }
            guard path.lowercased().hasSuffix(".onnx") else {
                throw HuggingFaceResolveError.noCompatibleModelFound(
                    "The link points to a file that is not a Piper .onnx model.")
            }
            return ParsedLink(owner: owner, repo: repo, revision: segments[3], target: .file(path: path))
        case "tree":
            guard segments.count >= 4, isSafeIdentifier(segments[3]) else {
                throw HuggingFaceResolveError.invalidURL("expected a link to a folder inside the repository")
            }
            let path = segments.count > 4 ? segments[4...].joined(separator: "/") : ""
            return ParsedLink(owner: owner, repo: repo, revision: segments[3], target: .tree(path: path))
        default:
            throw HuggingFaceResolveError.invalidURL("expected a repository, folder, or .onnx file link")
        }
    }

    // MARK: URL building

    private static let pathSafe = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func hfURL(_ segments: [String]) -> URL? {
        var encoded: [String] = []
        for segment in segments {
            guard let value = segment.addingPercentEncoding(withAllowedCharacters: pathSafe) else { return nil }
            encoded.append(value)
        }
        return URL(string: "https://huggingface.co/" + encoded.joined(separator: "/"))
    }

    private static func repoFileURL(_ link: ParsedLink, kind: String, path: String) -> URL? {
        hfURL([link.owner, link.repo, kind, link.revision] + path.split(separator: "/").map(String.init))
    }

    // MARK: Resolve

    public func resolve(urlString: String) async throws -> ResolvedHuggingFaceModel {
        let initialLink = try Self.parse(urlString)
        var effectiveLink = initialLink
        var extraWarnings: [String] = []
        let onnxPath: String
        var knownSize: Int64?
        var repoLicense: String?

        switch initialLink.target {
        case let .file(path):
            onnxPath = path
            let meta = await fetchRepoMetadata(initialLink)
            repoLicense = meta.license
            if let sha = meta.commitSHA {
                effectiveLink = initialLink.withRevision(sha)
            }
            let parent = path.split(separator: "/").dropLast().map(String.init)
            if let listingURL = Self.hfURL(["api", "models", effectiveLink.owner, effectiveLink.repo, "tree", effectiveLink.revision] + parent),
               let data = await fetchOptional(listingURL, maxBytes: Self.maxAPIMetadataBytes),
               let entries = Self.parseTreeListing(data) {
                guard let match = entries.first(where: { $0.isFile && $0.path == path }) else {
                    throw HuggingFaceResolveError.noCompatibleModelFound(
                        "The file \(path) was not found at revision \(effectiveLink.revision).")
                }
                knownSize = match.size
            } else {
                extraWarnings.append("The .onnx model file's existence and size could not be pre-verified in the folder listing before download.")
            }

        case let .tree(path):
            let meta = await fetchRepoMetadata(initialLink)
            repoLicense = meta.license
            if let sha = meta.commitSHA {
                effectiveLink = initialLink.withRevision(sha)
            }
            let parent = path.split(separator: "/").map(String.init)
            guard let listingURL = Self.hfURL(["api", "models", effectiveLink.owner, effectiveLink.repo, "tree", effectiveLink.revision] + parent) else {
                throw HuggingFaceResolveError.invalidURL("the folder path could not be encoded")
            }
            let data = try await fetchRequired(listingURL, maxBytes: Self.maxAPIMetadataBytes)
            guard let entries = Self.parseTreeListing(data) else {
                throw HuggingFaceResolveError.incompatibleModel("Hugging Face returned a folder listing that was not understood.")
            }
            let fileEntries = entries.filter(\.isFile)
            let hasSubfolders = entries.contains { !$0.isFile }
            if !fileEntries.contains(where: { $0.path.lowercased().hasSuffix(".onnx") }) && hasSubfolders {
                throw HuggingFaceResolveError.noCompatibleModelFound(
                    "This folder contains subfolders rather than a single voice; open a specific voice subfolder or .onnx file link.")
            }
            let chosen = try Self.chooseSingleVoice(
                from: fileEntries.map { ($0.path, $0.size) },
                context: "folder")
            onnxPath = chosen.path
            knownSize = chosen.size

        case .repoRoot:
            guard let apiURL = Self.hfURL(["api", "models", initialLink.owner, initialLink.repo]),
                  let withBlobs = URL(string: apiURL.absoluteString + "?blobs=true")
            else { throw HuggingFaceResolveError.invalidURL("the repository name could not be encoded") }
            let data = try await fetchRequired(withBlobs, maxBytes: Self.maxAPIMetadataBytes)
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw HuggingFaceResolveError.incompatibleModel("Hugging Face returned repository data that was not understood.")
            }
            if let sha = object["sha"] as? String, Self.isCommitSHA(sha) {
                effectiveLink = initialLink.withRevision(sha)
            }
            let siblings = (object["siblings"] as? [[String: Any]]) ?? []
            let files: [(path: String, size: Int64?)] = siblings.compactMap { sibling in
                guard let name = sibling["rfilename"] as? String else { return nil }
                return (name, Self.sizeValue(sibling))
            }
            let chosen = try Self.chooseSingleVoice(from: files, context: "repository")
            onnxPath = chosen.path
            knownSize = chosen.size
            repoLicense = Self.licenseFromRepoObject(object)
        }

        if !Self.isCommitSHA(effectiveLink.revision) {
            extraWarnings.append("Could not resolve an immutable commit SHA; download uses mutable ref '\(effectiveLink.revision)'.")
        }

        // Path safety for the chosen file.
        let components = onnxPath.split(separator: "/").map(String.init)
        guard let fileName = components.last,
              components.allSatisfy({ LocalModelImporter.isSafeFilename($0) }),
              fileName.lowercased().hasSuffix(".onnx")
        else { throw HuggingFaceResolveError.invalidURL("the voice path contains an unsafe name") }
        let voiceID = String(fileName.dropLast(".onnx".count))
        guard LocalModelImporter.isSafeFilename(voiceID) else {
            throw HuggingFaceResolveError.invalidURL("the voice name is not safe to use as a file name")
        }

        guard let modelURL = Self.repoFileURL(effectiveLink, kind: "resolve", path: onnxPath),
              let configURL = Self.repoFileURL(effectiveLink, kind: "resolve", path: onnxPath + ".json"),
              let cardURL = Self.repoFileURL(
                  effectiveLink, kind: "resolve",
                  path: (components.dropLast() + ["MODEL_CARD"]).joined(separator: "/"))
        else { throw HuggingFaceResolveError.invalidURL("the voice path could not be encoded") }

        // Required: bounded origin-only config fetch.
        let configData: Data
        do {
            configData = try await transport.fetchData(
                from: configURL, maxBytes: LocalModelImporter.maxConfigBytes, policy: .huggingFaceOriginOnly)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VoiceTransportError where error.isNotFound {
            throw HuggingFaceResolveError.missingConfigFile(expectedPath: onnxPath + ".json")
        } catch {
            throw HuggingFaceResolveError.networkError(error.localizedDescription)
        }
        let config: (sampleRate: Double, phonemeType: String)
        do {
            config = try LocalModelImporter.validateConfigData(configData)
        } catch let error as ModelImportError {
            throw HuggingFaceResolveError.incompatibleModel(error.errorDescription ?? "the config was rejected")
        }

        // Optional: bounded origin-only MODEL_CARD fetch.
        var cardText: String?
        if let cardData = await fetchOptional(cardURL, maxBytes: LocalModelImporter.maxModelCardBytes),
           let text = String(data: cardData, encoding: .utf8) {
            cardText = text
        }
        let card = cardText.map(Self.parseModelCard)
        let evaluation = Self.evaluate(
            voiceID: voiceID, onnxPath: onnxPath, cardText: cardText, card: card, repoLicense: repoLicense)

        let sourceURL: URL?
        switch effectiveLink.target {
        case .file: sourceURL = Self.repoFileURL(effectiveLink, kind: "blob", path: onnxPath)
        case let .tree(path): sourceURL = Self.repoFileURL(effectiveLink, kind: "tree", path: path)
        case .repoRoot: sourceURL = Self.hfURL([effectiveLink.owner, effectiveLink.repo])
        }
        guard let sourceURL else { throw HuggingFaceResolveError.invalidURL("the source link could not be rebuilt") }

        return ResolvedHuggingFaceModel(
            id: voiceID,
            displayName: voiceID.replacingOccurrences(of: "-", with: " "),
            repoID: effectiveLink.repoID,
            revision: effectiveLink.revision,
            sourceURL: sourceURL,
            modelURL: modelURL,
            configURL: configURL,
            modelCardURL: cardURL,
            sizeBytes: knownSize,
            sampleRate: config.sampleRate,
            phonemeType: config.phonemeType,
            licenseName: evaluation.licenseName,
            licenseDetails: evaluation.licenseDetails,
            lineageSummary: card?.training,
            warnings: extraWarnings + evaluation.warnings
        )
    }

    // MARK: Fetch helpers

    private func fetchRequired(_ url: URL, maxBytes: Int) async throws -> Data {
        do {
            return try await transport.fetchData(from: url, maxBytes: maxBytes, policy: .huggingFaceOriginOnly)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HuggingFaceResolveError.networkError(error.localizedDescription)
        }
    }

    /// Best-effort metadata fetch; any failure just means that piece of information is unavailable.
    private func fetchOptional(_ url: URL, maxBytes: Int) async -> Data? {
        try? await transport.fetchData(from: url, maxBytes: maxBytes, policy: .huggingFaceOriginOnly)
    }

    private func fetchRepoMetadata(_ link: ParsedLink) async -> (license: String?, commitSHA: String?) {
        let candidates = [
            Self.hfURL(["api", "models", link.owner, link.repo, "revision", link.revision]),
            Self.hfURL(["api", "models", link.owner, link.repo]),
        ].compactMap { $0 }

        for url in candidates {
            guard let data = await fetchOptional(url, maxBytes: Self.maxAPIMetadataBytes),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            let license = Self.licenseFromRepoObject(object)
            let sha = (object["sha"] as? String).flatMap { Self.isCommitSHA($0) ? $0 : nil }
            return (license, sha)
        }
        return (nil, nil)
    }

    private static func licenseFromRepoObject(_ object: [String: Any]) -> String? {
        if let card = object["cardData"] as? [String: Any], let license = card["license"] as? String, !license.isEmpty {
            return license
        }
        if let tags = object["tags"] as? [String], let tag = tags.first(where: { $0.hasPrefix("license:") }) {
            return String(tag.dropFirst("license:".count))
        }
        return nil
    }

    // MARK: Listing parsing

    private struct TreeEntry {
        let path: String
        let isFile: Bool
        let size: Int64?
    }

    private static func sizeValue(_ dict: [String: Any]) -> Int64? {
        if let lfs = dict["lfs"] as? [String: Any], let size = (lfs["size"] as? NSNumber)?.int64Value { return size }
        return (dict["size"] as? NSNumber)?.int64Value
    }

    private static func parseTreeListing(_ data: Data) -> [TreeEntry]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return array.compactMap { entry in
            guard let path = entry["path"] as? String else { return nil }
            let type = (entry["type"] as? String) ?? "file"
            return TreeEntry(path: path, isFile: type == "file", size: sizeValue(entry))
        }
    }

    /// Accepts only exactly one `.onnx` with a sibling `.onnx.json`.
    private static func chooseSingleVoice(
        from files: [(path: String, size: Int64?)],
        context: String
    ) throws -> (path: String, size: Int64?) {
        let paths = Set(files.map(\.path))
        let onnx = files.filter { $0.path.lowercased().hasSuffix(".onnx") }
        let pairs = onnx.filter { paths.contains($0.path + ".json") }.sorted { $0.path < $1.path }

        if pairs.count > 1 {
            throw HuggingFaceResolveError.ambiguousRepository(candidates: Array(pairs.map(\.path).prefix(10)))
        }
        if let only = pairs.first {
            if onnx.count > 1 {
                throw HuggingFaceResolveError.ambiguousRepository(candidates: Array(onnx.map(\.path).sorted().prefix(10)))
            }
            return only
        }
        if let orphan = onnx.first {
            throw HuggingFaceResolveError.missingConfigFile(expectedPath: orphan.path + ".json")
        }
        let foreign = files.contains { path, _ in
            let lower = path.lowercased()
            return [".safetensors", ".bin", ".pt", ".pth", ".ckpt", ".gguf", ".py"].contains { lower.hasSuffix($0) }
        }
        let extra = foreign
            ? "This \(context) holds PyTorch/safetensors-style files, which LocalTTS does not support."
            : "This \(context) has no Piper .onnx voice with a matching .onnx.json config."
        throw HuggingFaceResolveError.noCompatibleModelFound(extra)
    }

    // MARK: MODEL_CARD parsing and license evaluation

    struct CardInfo: Equatable {
        var license: String?
        var training: String?
    }

    static func parseModelCard(_ text: String) -> CardInfo {
        var info = CardInfo()
        var inTrainingSection = false
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let heading = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces).lowercased()
                inTrainingSection = heading.hasPrefix("training")
                continue
            }
            while let first = line.first, first == "*" || first == "-" || first == "•" {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            let lower = line.lowercased()
            if lower.hasPrefix("license:") {
                let value = line.dropFirst("license:".count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty, info.license == nil { info.license = value }
            } else if lower.hasPrefix("training:") {
                let value = line.dropFirst("training:".count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty, info.training == nil { info.training = value }
            } else if inTrainingSection, !line.isEmpty, info.training == nil {
                info.training = line
            }
        }
        return info
    }

    struct Evaluation {
        let licenseName: String
        let licenseDetails: String
        let warnings: [String]
    }

    static func evaluate(
        voiceID: String,
        onnxPath: String,
        cardText: String?,
        card: CardInfo?,
        repoLicense: String?
    ) -> Evaluation {
        var warnings: [String] = []
        let cardLicense = card?.license
        let licenseName = cardLicense ?? repoLicense ?? "Unknown (not stated)"

        var detailParts: [String] = []
        if let cardLicense {
            detailParts.append("Dataset license (MODEL_CARD): \"\(cardLicense)\".")
            warnings.append("The License line on a Piper MODEL_CARD covers only the voice's dataset, not any fine-tune base model or a separate grant for the trained weights. Check the full lineage before relying on it.")
        }
        if let repoLicense {
            detailParts.append("Repository metadata tag: \"\(repoLicense)\" (applies to the repository metadata, not necessarily this voice's dataset or trained weights).")
        }
        if detailParts.isEmpty {
            detailParts.append("No license metadata was found for the repository tag, dataset, or trained weights.")
        } else {
            detailParts.append("Trained weights: no separate license grant is verified automatically.")
        }
        let licenseDetails = detailParts.joined(separator: " ")

        if cardText == nil {
            warnings.append("No MODEL_CARD was found next to this voice, so its dataset license and training lineage could not be checked. Review the model's source page before downloading.")
        }
        if cardLicense == nil && repoLicense == nil {
            warnings.append("No license information was found for this voice. Do not assume it is free to use.")
        }

        let judged = [cardLicense, card?.training, repoLicense].compactMap { $0 }.joined(separator: " ").lowercased()
        let tokens = Set(judged.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        if tokens.contains("nc") || judged.contains("non-commercial") || judged.contains("noncommercial")
            || judged.contains("non commercial") {
            warnings.append("The stated license or lineage looks non-commercial (NC). It may not allow commercial use.")
        }
        if judged.contains("blizzard") || judged.contains("research") {
            warnings.append("The stated license or lineage mentions research-only or Blizzard Challenge data. Those terms can restrict use outside research.")
        }
        let lineageProbe = ([voiceID, onnxPath, card?.training, cardLicense].compactMap { $0 }).joined(separator: " ").lowercased()
        if lineageProbe.contains("lessac") || lineageProbe.contains("ryan") {
            warnings.append("This voice is, or is fine-tuned from, a `lessac` or `ryan` voice. Their dataset lineage carries restrictive terms; verify them before any commercial use.")
        }
        if cardText?.lowercased().contains("all rights reserved") == true {
            warnings.append("The MODEL_CARD says \"all rights reserved\". You may not have permission to use or redistribute this voice.")
        }
        return Evaluation(licenseName: licenseName, licenseDetails: licenseDetails, warnings: warnings)
    }
}
