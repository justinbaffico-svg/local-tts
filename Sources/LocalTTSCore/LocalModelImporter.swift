import CoreFoundation
import Darwin
import Foundation

// MARK: - Results and errors

public struct ModelImportResult: Sendable, Equatable {
    public let voiceID: String
    public let installedModelURL: URL
    public let installedConfigURL: URL
    public let installedModelCardURL: URL?
    public let warnings: [String]
    public let sampleRate: Double

    public init(
        voiceID: String,
        installedModelURL: URL,
        installedConfigURL: URL,
        installedModelCardURL: URL?,
        warnings: [String],
        sampleRate: Double
    ) {
        self.voiceID = voiceID
        self.installedModelURL = installedModelURL
        self.installedConfigURL = installedConfigURL
        self.installedModelCardURL = installedModelCardURL
        self.warnings = warnings
        self.sampleRate = sampleRate
    }
}

public enum ModelImportError: LocalizedError, Sendable, Equatable {
    case missingModelFile(String)
    case emptyModelFile(String)
    case missingConfigFile(String)
    case invalidConfigJSON(String)
    case invalidSampleRate(Double?)
    case unsupportedPhonemeType(String)
    case missingPhonemeMap
    case missingRequiredField(String)
    case configTooLarge(Int)
    case unsafeFilename(String)
    case unsafeDestination(String)
    case alreadyExists(String)
    case copyFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .missingModelFile(detail):
            return "The voice model file could not be used: \(detail)"
        case let .emptyModelFile(name):
            return "The model file \(name) is empty (0 bytes), so it cannot be a complete voice model."
        case let .missingConfigFile(name):
            return "The voice's config file (\(name)) was not found."
        case let .invalidConfigJSON(detail):
            return "The voice config is not valid JSON: \(detail)"
        case let .invalidSampleRate(rate):
            if let rate { return "The voice config declares an unusable sample rate (\(rate) Hz)." }
            return "The voice config does not declare audio.sample_rate."
        case let .unsupportedPhonemeType(type):
            return "This voice needs the phonemizer \"\(type)\", which LocalTTS does not support. LocalTTS runs fully offline and only supports the \"espeak\" and \"text\" phoneme types."
        case .missingPhonemeMap:
            return "The voice config has no valid phoneme_id_map, so the model cannot be driven."
        case let .missingRequiredField(field):
            return "The voice config is missing or has an invalid required field \"\(field)\"."
        case let .configTooLarge(limit):
            return "The file exceeds the maximum allowed size (\(limit) bytes)."
        case let .unsafeFilename(name):
            return "The file name \"\(name)\" is not allowed (it is hidden, contains \"..\", a slash, or control characters)."
        case let .unsafeDestination(detail):
            return "The model storage location is not safe: \(detail)"
        case let .alreadyExists(id):
            return "A voice named \(id) is already installed."
        case let .copyFailed(detail):
            return "Copying the voice files failed: \(detail)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .missingModelFile:
            return "Choose an existing Piper voice file that ends in .onnx."
        case .emptyModelFile:
            return "Download the model again; the previous download was probably interrupted."
        case .missingConfigFile:
            return "Put the matching <voice>.onnx.json file directly next to the .onnx file, or use Import (Copy)."
        case .invalidConfigJSON:
            return "Re-download the <voice>.onnx.json file from the same source as the model."
        case .invalidSampleRate:
            return "Use the config published with this exact model. audio.sample_rate must be between 8,000 and 96,000 Hz."
        case .unsupportedPhonemeType:
            return "Choose a Piper voice that uses the espeak phonemizer. Most English Piper voices do."
        case .missingPhonemeMap:
            return "Use the config published with this exact model; it should contain a non-empty phoneme_id_map mapping symbols to integer ID arrays."
        case .missingRequiredField:
            return "Use a complete Piper config published with this model (requires audio.sample_rate, num_symbols, num_speakers, espeak.voice, and phoneme_id_map)."
        case .configTooLarge:
            return "Verify that you selected a small Piper .onnx.json config or MODEL_CARD file, not model weights."
        case .unsafeFilename:
            return "Rename the file to a plain name such as en_US-voice-medium.onnx and try again."
        case .unsafeDestination:
            return "Choose a regular folder outside any .app bundle and avoid symlinked model directories."
        case .alreadyExists:
            return "Remove the existing voice first, or choose to replace it."
        case .copyFailed:
            return "Check free disk space and folder permissions, then try again. Your original files were not changed."
        }
    }
}

public struct ModelDiagnosticIssue: Sendable, Equatable, Identifiable {
    public enum Severity: Sendable, Equatable {
        case error
        case warning
    }

    public let id: String
    public let severity: Severity
    public let fileName: String
    public let title: String
    public let detail: String
    public let recoverySuggestion: String

    public init(
        id: String,
        severity: Severity,
        fileName: String,
        title: String,
        detail: String,
        recoverySuggestion: String
    ) {
        self.id = id
        self.severity = severity
        self.fileName = fileName
        self.title = title
        self.detail = detail
        self.recoverySuggestion = recoverySuggestion
    }
}

// MARK: - Importer

/// Validates, links, and imports local Piper voice files. Never executes, loads, or interprets model weights:
/// the only file content ever parsed is the small `.onnx.json` config.
public enum LocalModelImporter {
    public static let supportedPhonemeTypes: [String] = ["espeak", "text"]
    public static let allowedSampleRates: ClosedRange<Double> = 8_000 ... 96_000
    public static let maxConfigBytes = 2 * 1024 * 1024
    public static let maxModelCardBytes = 512 * 1024

    // MARK: Safety helpers

    public static func isSafeFilename(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix(".") { return false }
        if name.contains("..") || name.contains("/") || name.contains("\\") || name.contains("\0") { return false }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return false }
        return true
    }

    /// Canonical, case-insensitive check that rejects any path inside a `.app` bundle, including symlinks
    /// whose target resolves into a bundle and non-existent subdirectories beneath an existing bundle ancestor.
    public static func isInsideAppBundle(_ url: URL) -> Bool {
        func hasAppComponent(_ candidate: URL) -> Bool {
            candidate.pathComponents.contains { $0.lowercased().hasSuffix(".app") }
        }
        let standardized = url.standardizedFileURL
        if hasAppComponent(standardized) { return true }

        let canonical = resolveNearestExistingAncestor(for: standardized)
        return hasAppComponent(canonical)
    }

    private static func resolveNearestExistingAncestor(for url: URL) -> URL {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailing: [String] = []
        while current.path != "/" && !fm.fileExists(atPath: current.path) {
            let name = current.lastPathComponent
            if name.isEmpty || name == "/" { break }
            trailing.append(name)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath()
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    public static func isRegularFileNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    public static func isRealDirectoryNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func isRegularFileFollowingSymlink(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func entryExistsNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    public static func ensureSafeManagedDirectory(_ url: URL) throws {
        guard !isInsideAppBundle(url) else {
            throw ModelImportError.unsafeDestination("Model storage cannot be inside a .app bundle.")
        }
        var st = stat()
        if lstat(url.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw ModelImportError.unsafeDestination("\"\(url.lastPathComponent)\" must be a real folder, not a symlink or file.")
            }
            return
        }
        if errno != ENOENT {
            throw ModelImportError.unsafeDestination("Could not inspect \"\(url.path)\" (error \(errno)).")
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw ModelImportError.copyFailed(error.localizedDescription)
        }
        guard !isInsideAppBundle(url) else {
            throw ModelImportError.unsafeDestination("Model storage cannot be inside a .app bundle.")
        }
        guard isRealDirectoryNoFollow(url) else {
            throw ModelImportError.unsafeDestination("\"\(url.lastPathComponent)\" must be a real folder, not a symlink or file.")
        }
    }

    public static func readBoundedRegularFile(at url: URL, maxBytes: Int, allowSymlink: Bool = false) throws -> Data {
        let flags = O_RDONLY | O_CLOEXEC | (allowSymlink ? 0 : O_NOFOLLOW)
        let fd = open(url.path, flags)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT {
                throw ModelImportError.missingConfigFile(url.lastPathComponent)
            }
            if code == ELOOP {
                throw ModelImportError.unsafeDestination("\"\(url.lastPathComponent)\" cannot be a symlink.")
            }
            throw ModelImportError.invalidConfigJSON("could not open \(url.lastPathComponent) (error \(code))")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ModelImportError.missingConfigFile("\(url.lastPathComponent) is not a regular file")
        }
        if st.st_size > off_t(maxBytes) {
            throw ModelImportError.configTooLarge(maxBytes)
        }

        var data = Data()
        data.reserveCapacity(min(maxBytes, max(0, Int(st.st_size))))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ModelImportError.invalidConfigJSON("could not read \(url.lastPathComponent) (error \(errno))")
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > maxBytes {
                throw ModelImportError.configTooLarge(maxBytes)
            }
        }
        return data
    }

    // MARK: Companion discovery

    public static func autoDetectCompanionFiles(for modelURL: URL) -> (configURL: URL?, modelCardURL: URL?) {
        let directory = modelURL.deletingLastPathComponent()
        let stem = modelURL.deletingPathExtension().lastPathComponent

        let configCandidates = [
            URL(fileURLWithPath: modelURL.path + ".json"),
            directory.appendingPathComponent("\(stem).onnx.json"),
        ]
        let cardCandidates = [
            directory.appendingPathComponent("\(stem).MODEL_CARD.md"),
            directory.appendingPathComponent("MODEL_CARD"),
            directory.appendingPathComponent("MODEL_CARD.md"),
        ]
        func firstExisting(_ urls: [URL]) -> URL? {
            urls.first { isRegularFileFollowingSymlink($0) }
        }
        return (firstExisting(configCandidates), firstExisting(cardCandidates))
    }

    // MARK: Validation

    private static func positiveInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue.rounded() == number.doubleValue,
              number.doubleValue >= 1,
              number.doubleValue <= Double(Int.max)
        else { return nil }
        return number.intValue
    }

    /// Pure config validation shared by the importer, Piper engine, Hugging Face resolver, and voice manager.
    /// Matches required fields in installed `piper_tts/config.py` (`PiperConfig.from_dict`).
    public static func validateConfigData(_ data: Data) throws -> (sampleRate: Double, phonemeType: String) {
        guard data.count <= maxConfigBytes else {
            throw ModelImportError.configTooLarge(maxConfigBytes)
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ModelImportError.invalidConfigJSON(error.localizedDescription)
        }
        guard let root = object as? [String: Any] else {
            throw ModelImportError.invalidConfigJSON("the top-level value is not an object")
        }

        let audio = root["audio"] as? [String: Any]
        guard let rawRate = audio?["sample_rate"] else { throw ModelImportError.invalidSampleRate(nil) }
        guard let rateNumber = rawRate as? NSNumber,
              CFGetTypeID(rateNumber) != CFBooleanGetTypeID(),
              rateNumber.doubleValue.isFinite,
              allowedSampleRates.contains(rateNumber.doubleValue)
        else {
            let numeric = (rawRate as? NSNumber).flatMap { CFGetTypeID($0) != CFBooleanGetTypeID() ? $0.doubleValue : nil }
            throw ModelImportError.invalidSampleRate(numeric)
        }

        guard positiveInteger(root["num_symbols"]) != nil else {
            throw ModelImportError.missingRequiredField("num_symbols")
        }
        guard positiveInteger(root["num_speakers"]) != nil else {
            throw ModelImportError.missingRequiredField("num_speakers")
        }
        guard let espeak = root["espeak"] as? [String: Any],
              let espeakVoice = espeak["voice"] as? String,
              !espeakVoice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ModelImportError.missingRequiredField("espeak.voice")
        }

        let phonemeType: String
        if let rawType = root["phoneme_type"] {
            guard let typeString = rawType as? String else {
                throw ModelImportError.unsupportedPhonemeType(String(describing: rawType))
            }
            phonemeType = typeString
        } else {
            phonemeType = "espeak"
        }
        guard supportedPhonemeTypes.contains(phonemeType) else {
            throw ModelImportError.unsupportedPhonemeType(phonemeType)
        }

        guard let map = root["phoneme_id_map"] as? [String: Any], !map.isEmpty else {
            throw ModelImportError.missingPhonemeMap
        }
        for (_, rawIDs) in map {
            guard let ids = rawIDs as? [Any], !ids.isEmpty,
                  ids.allSatisfy({
                      guard let n = $0 as? NSNumber,
                            CFGetTypeID(n) != CFBooleanGetTypeID(),
                            n.doubleValue.isFinite,
                            n.doubleValue.rounded() == n.doubleValue
                      else { return false }
                      return true
                  })
            else {
                throw ModelImportError.missingPhonemeMap
            }
        }
        return (rateNumber.doubleValue, phonemeType)
    }

    public static func validate(
        modelURL: URL,
        configURL: URL,
        requireNoFollow: Bool = false
    ) throws -> (voiceID: String, sampleRate: Double) {
        let fileName = modelURL.lastPathComponent
        guard isSafeFilename(fileName), isSafeFilename((modelURL.path as NSString).lastPathComponent) else {
            throw ModelImportError.unsafeFilename(fileName)
        }
        guard modelURL.pathExtension.lowercased() == "onnx" else {
            throw ModelImportError.missingModelFile("\(fileName) is not a .onnx file")
        }
        var st = stat()
        let statOK = requireNoFollow ? (lstat(modelURL.path, &st) == 0) : (stat(modelURL.path, &st) == 0)
        guard statOK, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ModelImportError.missingModelFile("\(fileName) does not exist or is not a regular file")
        }
        guard st.st_size > 0 else { throw ModelImportError.emptyModelFile(fileName) }

        let data: Data
        do {
            data = try readBoundedRegularFile(at: configURL, maxBytes: maxConfigBytes, allowSymlink: !requireNoFollow)
        } catch let error as ModelImportError {
            throw error
        } catch {
            throw ModelImportError.invalidConfigJSON("could not read \(configURL.lastPathComponent): \(error.localizedDescription)")
        }
        let config = try validateConfigData(data)
        return (modelURL.deletingPathExtension().lastPathComponent, config.sampleRate)
    }

    /// Validates a model the user already has on disk so it can be used in place. Never copies, moves, or modifies it.
    /// Requires the config file to sit directly next to the `.onnx` file (`<model>.onnx.json`).
    public static func validateExistingLocalModel(modelURL: URL, configURL: URL?) throws -> ModelImportResult {
        guard !isInsideAppBundle(modelURL) else {
            throw ModelImportError.unsafeDestination("Linked voice models must be stored outside any .app bundle.")
        }
        let expectedConfig = modelURL.appendingPathExtension("json")
        if let configURL, configURL.standardizedFileURL != expectedConfig.standardizedFileURL {
            throw ModelImportError.missingConfigFile(
                "In-place linking requires \(expectedConfig.lastPathComponent) directly next to \(modelURL.lastPathComponent). Move the config next to the model or use Import (Copy)."
            )
        }
        let companions = autoDetectCompanionFiles(for: modelURL)
        let validated = try validate(modelURL: modelURL, configURL: expectedConfig, requireNoFollow: false)
        var warnings: [String] = []
        if companions.modelCardURL == nil {
            warnings.append(missingModelCardWarning(voiceID: validated.voiceID))
        }
        return ModelImportResult(
            voiceID: validated.voiceID,
            installedModelURL: modelURL,
            installedConfigURL: expectedConfig,
            installedModelCardURL: companions.modelCardURL,
            warnings: warnings,
            sampleRate: validated.sampleRate
        )
    }

    // MARK: Import (copy)

    /// Copies a validated voice into `destinationDirectory`. The originals are only ever read.
    public static func importModel(
        modelURL: URL,
        configURL: URL?,
        modelCardURL: URL?,
        into destinationDirectory: URL,
        overwrite: Bool = false
    ) throws -> ModelImportResult {
        let fm = FileManager.default
        let companions = autoDetectCompanionFiles(for: modelURL)
        guard let sourceConfig = configURL ?? companions.configURL else {
            throw ModelImportError.missingConfigFile("\(modelURL.lastPathComponent).json")
        }
        let sourceCard = modelCardURL ?? companions.modelCardURL
        let validated = try validate(modelURL: modelURL, configURL: sourceConfig, requireNoFollow: false)
        let voiceID = validated.voiceID

        try ensureSafeManagedDirectory(destinationDirectory)

        let destModel = destinationDirectory.appendingPathComponent("\(voiceID).onnx")
        let destConfig = destinationDirectory.appendingPathComponent("\(voiceID).onnx.json")
        let destCard = destinationDirectory.appendingPathComponent("\(voiceID).MODEL_CARD.md")

        if !overwrite, entryExistsNoFollow(destModel) || entryExistsNoFollow(destConfig) {
            throw ModelImportError.alreadyExists(voiceID)
        }

        let staging = destinationDirectory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        defer {
            if isRealDirectoryNoFollow(staging) {
                try? fm.removeItem(at: staging)
            }
        }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            guard isRealDirectoryNoFollow(staging) else {
                throw ModelImportError.unsafeDestination("Staging directory must not be a symlink.")
            }
            let stagedModel = staging.appendingPathComponent("\(voiceID).onnx")
            let stagedConfig = staging.appendingPathComponent("\(voiceID).onnx.json")
            let stagedCard = staging.appendingPathComponent("\(voiceID).MODEL_CARD.md")
            try fm.copyItem(at: modelURL, to: stagedModel)
            let configData = try readBoundedRegularFile(at: sourceConfig, maxBytes: maxConfigBytes, allowSymlink: true)
            _ = try validateConfigData(configData)
            try configData.write(to: stagedConfig, options: [.atomic])

            var pairs: [(staged: URL, destination: URL)] = [(stagedConfig, destConfig)]
            var copiedCard = false
            if let sourceCard {
                let cardData = try readBoundedRegularFile(at: sourceCard, maxBytes: maxModelCardBytes, allowSymlink: true)
                try cardData.write(to: stagedCard, options: [.atomic])
                pairs.append((stagedCard, destCard))
                copiedCard = true
            }
            pairs.append((stagedModel, destModel))

            let backup = staging.appendingPathComponent("backup", isDirectory: true)
            try commitStagedFiles(pairs, in: destinationDirectory, backupDirectory: backup)

            var warnings: [String] = []
            if !copiedCard { warnings.append(missingModelCardWarning(voiceID: voiceID)) }
            return ModelImportResult(
                voiceID: voiceID,
                installedModelURL: destModel,
                installedConfigURL: destConfig,
                installedModelCardURL: copiedCard ? destCard : nil,
                warnings: warnings,
                sampleRate: validated.sampleRate
            )
        } catch let error as ModelImportError {
            throw error
        } catch {
            throw ModelImportError.copyFailed(error.localizedDescription)
        }
    }

    /// Commits a batch of staged regular files into `destinationDirectory` with rollback of all moved/replaced items
    /// if any step fails. Refuses to overwrite symlinks or directories.
    static func commitStagedFiles(
        _ pairs: [(staged: URL, destination: URL)],
        in destinationDirectory: URL,
        backupDirectory: URL
    ) throws {
        try ensureSafeManagedDirectory(destinationDirectory)
        let fm = FileManager.default
        let expectedDir = destinationDirectory.standardizedFileURL

        for (staged, destination) in pairs {
            guard destination.deletingLastPathComponent().standardizedFileURL == expectedDir,
                  isSafeFilename(destination.lastPathComponent)
            else {
                throw ModelImportError.unsafeDestination("Invalid target path for \(destination.lastPathComponent).")
            }
            guard isRegularFileNoFollow(staged) else {
                throw ModelImportError.unsafeDestination("Staged file \(staged.lastPathComponent) is not a regular file.")
            }
            if entryExistsNoFollow(destination) && !isRegularFileNoFollow(destination) {
                throw ModelImportError.unsafeDestination("Existing target \(destination.lastPathComponent) is not a regular file.")
            }
        }

        if entryExistsNoFollow(backupDirectory) {
            throw ModelImportError.unsafeDestination("Backup directory already exists.")
        }
        try fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        guard isRealDirectoryNoFollow(backupDirectory) else {
            throw ModelImportError.unsafeDestination("Backup directory must not be a symlink.")
        }

        var backups: [(backup: URL, original: URL)] = []
        var placed: [URL] = []
        do {
            for (_, destination) in pairs where isRegularFileNoFollow(destination) {
                let backup = backupDirectory.appendingPathComponent(destination.lastPathComponent)
                try fm.moveItem(at: destination, to: backup)
                backups.append((backup, destination))
            }
            for (staged, destination) in pairs {
                try fm.moveItem(at: staged, to: destination)
                placed.append(destination)
            }
        } catch {
            for url in placed.reversed() {
                _ = Darwin.unlink(url.path)
            }
            for entry in backups.reversed() {
                try? fm.moveItem(at: entry.backup, to: entry.original)
            }
            throw error
        }
    }

    /// Moves `source` onto `destination` atomically, replacing an existing file. Never touches anything else.
    static func atomicPlace(_ source: URL, at destination: URL) throws {
        let fm = FileManager.default
        if entryExistsNoFollow(destination) {
            guard isRegularFileNoFollow(destination) else {
                throw ModelImportError.unsafeDestination("Existing target \(destination.lastPathComponent) is not a regular file.")
            }
            _ = try fm.replaceItemAt(destination, withItemAt: source)
        } else {
            try fm.moveItem(at: source, to: destination)
        }
    }

    static func missingModelCardWarning(voiceID: String) -> String {
        "No MODEL_CARD found for \(voiceID). Its license and training lineage could not be recorded. Review the model's source page before relying on it."
    }

    // MARK: Diagnostics

    public static func scanDirectoryDiagnostics(at directoryURL: URL) -> [ModelDiagnosticIssue] {
        let fm = FileManager.default
        guard isRealDirectoryNoFollow(directoryURL),
              !isInsideAppBundle(directoryURL),
              let names = try? fm.contentsOfDirectory(atPath: directoryURL.path)
        else { return [] }
        let visible = Set(names.filter { !$0.hasPrefix(".") })
        var issues: [ModelDiagnosticIssue] = []

        var regularOnnx: Set<String> = []
        var regularJson: Set<String> = []

        for name in visible.sorted() {
            let lower = name.lowercased()
            guard lower.hasSuffix(".onnx") || lower.hasSuffix(".onnx.json") else { continue }
            let url = directoryURL.appendingPathComponent(name)
            if !isRegularFileNoFollow(url) {
                issues.append(ModelDiagnosticIssue(
                    id: "\(name)#not-regular-file",
                    severity: .error,
                    fileName: name,
                    title: "Unsupported symlink or folder",
                    detail: "\(name) is not a regular file in the managed folder.",
                    recoverySuggestion: "Replace it with a regular file, or use Link Existing Model for files outside this folder."))
                continue
            }
            if lower.hasSuffix(".onnx") {
                regularOnnx.insert(name)
            } else {
                regularJson.insert(name)
            }
        }

        for onnx in regularOnnx.sorted() {
            let url = directoryURL.appendingPathComponent(onnx)
            let stem = url.deletingPathExtension().lastPathComponent
            let configName = "\(onnx).json"

            var st = stat()
            let size = (lstat(url.path, &st) == 0) ? st.st_size : 0
            if size == 0 {
                let error = ModelImportError.emptyModelFile(onnx)
                issues.append(issue("empty-model", .error, onnx, "Empty model file", error))
            }

            if !regularJson.contains(configName) {
                issues.append(ModelDiagnosticIssue(
                    id: "\(onnx)#orphan-model",
                    severity: .error,
                    fileName: onnx,
                    title: "Missing config file",
                    detail: "\(onnx) has no matching \(configName), so it cannot be used.",
                    recoverySuggestion: "Add \(configName) from the same source as the model, or remove \(onnx)."))
            } else {
                let configURL = directoryURL.appendingPathComponent(configName)
                do {
                    let data = try readBoundedRegularFile(at: configURL, maxBytes: maxConfigBytes, allowSymlink: false)
                    _ = try validateConfigData(data)
                } catch let error as ModelImportError {
                    issues.append(issue("config", .error, configName, configTitle(for: error), error))
                } catch {
                    issues.append(ModelDiagnosticIssue(
                        id: "\(configName)#unreadable",
                        severity: .error,
                        fileName: configName,
                        title: "Config cannot be read",
                        detail: error.localizedDescription,
                        recoverySuggestion: "Check the file's permissions or download it again."))
                }
            }

            let hasCard = isRegularFileNoFollow(directoryURL.appendingPathComponent("\(stem).MODEL_CARD.md"))
                || isRegularFileNoFollow(directoryURL.appendingPathComponent("MODEL_CARD"))
                || isRegularFileNoFollow(directoryURL.appendingPathComponent("MODEL_CARD.md"))
            if !hasCard {
                issues.append(ModelDiagnosticIssue(
                    id: "\(onnx)#missing-card",
                    severity: .warning,
                    fileName: onnx,
                    title: "No MODEL_CARD",
                    detail: missingModelCardWarning(voiceID: stem),
                    recoverySuggestion: "Save the model's card next to it as \(stem).MODEL_CARD.md so its license stays with the voice."))
            }
        }

        for json in regularJson.sorted() {
            let onnx = String(json.dropLast(".json".count))
            if !regularOnnx.contains(onnx) {
                issues.append(ModelDiagnosticIssue(
                    id: "\(json)#orphan-config",
                    severity: .error,
                    fileName: json,
                    title: "Missing model file",
                    detail: "\(json) has no matching \(onnx).",
                    recoverySuggestion: "Add \(onnx) next to its config, or remove \(json)."))
            }
        }

        return issues.sorted {
            if $0.fileName != $1.fileName { return $0.fileName < $1.fileName }
            return $0.id < $1.id
        }
    }

    private static func issue(
        _ code: String,
        _ severity: ModelDiagnosticIssue.Severity,
        _ fileName: String,
        _ title: String,
        _ error: ModelImportError
    ) -> ModelDiagnosticIssue {
        ModelDiagnosticIssue(
            id: "\(fileName)#\(code)",
            severity: severity,
            fileName: fileName,
            title: title,
            detail: error.errorDescription ?? title,
            recoverySuggestion: error.recoverySuggestion ?? "Re-download the voice from its source.")
    }

    private static func configTitle(for error: ModelImportError) -> String {
        switch error {
        case .invalidConfigJSON: return "Invalid config JSON"
        case .invalidSampleRate: return "Unusable sample rate"
        case .unsupportedPhonemeType: return "Unsupported online phonemizer"
        case .missingPhonemeMap: return "Missing phoneme map"
        case .missingRequiredField: return "Missing required config field"
        case .configTooLarge: return "Config file too large"
        case .unsafeDestination: return "Unsafe config path"
        default: return "Config problem"
        }
    }

    // MARK: Manual fallback

    public static func manualFallbackInstructions(managedDirectory: URL) -> String {
        """
        Add a voice by hand:
        1. Get the voice files from the model's own source page, for example:
           - English Piper voices: \(HuggingFaceDiscoveryLinks.piperVoicesEnglishURL.absoluteString)
           - Search Hugging Face: \(HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL.absoluteString)
           You need:
           - <voice>.onnx  (the model)
           - <voice>.onnx.json  (its config)
           - <voice>.MODEL_CARD.md  (recommended; keeps the license and lineage with the voice)
        2. Copy them into this folder:
           \(managedDirectory.path)
        3. Reopen the voice list. The voice appears once both the .onnx and .onnx.json files are present.

        You can also leave the files where they are: choose "Link Existing Model" and select the .onnx file. LocalTTS reads it in place and never moves or edits your files.
        """
    }
}
