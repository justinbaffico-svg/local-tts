import AVFoundation
import Combine
import Darwin
import Foundation
import os

// MARK: - Transport

public enum VoiceHostPolicy: Sendable {
    case huggingFaceOriginOnly
    case huggingFaceCDN
}

/// Abstraction over the only network access in the voice stack. Production uses `URLSession`;
/// tests inject a mock so no real request is ever made. Implementations are only called after an explicit user action.
public protocol VoiceDownloadTransport: Sendable {
    func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (_ received: Int64, _ expected: Int64) -> Void
    ) async throws

    func fetchData(from url: URL) async throws -> Data

    func fetchData(from url: URL, maxBytes: Int, policy: VoiceHostPolicy) async throws -> Data
}

extension VoiceDownloadTransport {
    public func fetchData(from url: URL, maxBytes: Int, policy: VoiceHostPolicy) async throws -> Data {
        let data = try await fetchData(from: url)
        guard data.count <= maxBytes else {
            throw VoiceTransportError.responseTooLarge(maxBytes)
        }
        return data
    }
}

public enum VoiceTransportError: LocalizedError, Sendable, Equatable {
    case httpStatus(Int, String)
    case insecureURL(String)
    case disallowedRedirect(String)
    case responseTooLarge(Int)
    case invalidResponse
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case let .httpStatus(code, url): return "The server answered HTTP \(code) for \(url)."
        case let .insecureURL(url): return "Only https:// downloads are allowed (\(url))."
        case let .disallowedRedirect(url): return "Blocked redirect to disallowed host (\(url))."
        case let .responseTooLarge(limit): return "The server response exceeded the \(limit)-byte safety limit."
        case .invalidResponse: return "The server sent a response that was not understood."
        case let .cannotWrite(name): return "Could not write \(name) to disk."
        }
    }

    public var isNotFound: Bool {
        if case .httpStatus(404, _) = self { return true }
        return false
    }
}

/// `URLSession`-backed transport. Streams downloads to disk in 256 KiB chunks with progress,
/// enforces host policies on initial URLs and redirects, bounds metadata responses while streaming,
/// and honors Swift task cancellation between chunks.
public final class URLSessionVoiceDownloadTransport: VoiceDownloadTransport, Sendable {
    private let session: URLSession
    private static let chunkSize = 256 * 1024
    private static let defaultMetadataLimit = 2 * 1024 * 1024

    private final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        let policy: VoiceHostPolicy
        private let blockedURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

        init(policy: VoiceHostPolicy) {
            self.policy = policy
        }

        func takeBlockedURL() -> URL? {
            blockedURL.withLock { current in
                let value = current
                current = nil
                return value
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let target = request.url,
                  URLSessionVoiceDownloadTransport.isAllowedURL(target, policy: policy)
            else {
                blockedURL.withLock { $0 = request.url }
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    public static func isAllowedURL(_ url: URL, policy: VoiceHostPolicy) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              !host.isEmpty
        else { return false }

        switch policy {
        case .huggingFaceOriginOnly:
            return host == "huggingface.co" || host == "www.huggingface.co"
        case .huggingFaceCDN:
            return host == "huggingface.co"
                || host.hasSuffix(".huggingface.co")
                || host == "hf.co"
                || host.hasSuffix(".hf.co")
        }
    }

    public func fetchData(from url: URL) async throws -> Data {
        try await fetchData(from: url, maxBytes: Self.defaultMetadataLimit, policy: .huggingFaceOriginOnly)
    }

    public func fetchData(from url: URL, maxBytes: Int, policy: VoiceHostPolicy) async throws -> Data {
        try Self.requireAllowed(url, policy: policy)
        let delegate = RedirectGuardDelegate(policy: policy)
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url), delegate: delegate)
        if let blocked = delegate.takeBlockedURL() {
            throw VoiceTransportError.disallowedRedirect(blocked.absoluteString)
        }
        try Self.requireSuccess(response, url: url, policy: policy)
        if response.expectedContentLength > Int64(maxBytes) {
            throw VoiceTransportError.responseTooLarge(maxBytes)
        }

        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(min(maxBytes, Int(response.expectedContentLength)))
        }
        var chunk: [UInt8] = []
        chunk.reserveCapacity(min(Self.chunkSize, max(1, maxBytes)))
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 64 * 1024 {
                guard data.count + chunk.count <= maxBytes else {
                    throw VoiceTransportError.responseTooLarge(maxBytes)
                }
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                try Task.checkCancellation()
            }
        }
        if !chunk.isEmpty {
            guard data.count + chunk.count <= maxBytes else {
                throw VoiceTransportError.responseTooLarge(maxBytes)
            }
            data.append(contentsOf: chunk)
        }
        return data
    }

    public func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let policy: VoiceHostPolicy = .huggingFaceCDN
        try Self.requireAllowed(url, policy: policy)
        let delegate = RedirectGuardDelegate(policy: policy)
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url), delegate: delegate)
        if let blocked = delegate.takeBlockedURL() {
            throw VoiceTransportError.disallowedRedirect(blocked.absoluteString)
        }
        try Self.requireSuccess(response, url: url, policy: policy)
        let expected = response.expectedContentLength

        if LocalModelImporter.entryExistsNoFollow(destination) {
            guard LocalModelImporter.isRegularFileNoFollow(destination) else {
                throw VoiceTransportError.cannotWrite(destination.lastPathComponent)
            }
            _ = Darwin.unlink(destination.path)
        }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw VoiceTransportError.cannotWrite(destination.lastPathComponent)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        var buffer = [UInt8]()
        buffer.reserveCapacity(Self.chunkSize)
        var received: Int64 = 0
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= Self.chunkSize {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                try Task.checkCancellation()
                onProgress(received, expected)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
        onProgress(received, expected > 0 ? expected : received)
    }

    private static func requireAllowed(_ url: URL, policy: VoiceHostPolicy) throws {
        guard url.scheme?.lowercased() == "https" else {
            throw VoiceTransportError.insecureURL(url.absoluteString)
        }
        guard isAllowedURL(url, policy: policy) else {
            throw VoiceTransportError.disallowedRedirect(url.absoluteString)
        }
    }

    private static func requireSuccess(_ response: URLResponse, url: URL, policy: VoiceHostPolicy) throws {
        guard let http = response as? HTTPURLResponse else { throw VoiceTransportError.invalidResponse }
        if let finalURL = http.url, !isAllowedURL(finalURL, policy: policy) {
            throw VoiceTransportError.disallowedRedirect(finalURL.absoluteString)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw VoiceTransportError.httpStatus(http.statusCode, url.absoluteString)
        }
    }
}

// MARK: - Provenance, state, and errors

public struct InstalledVoiceProvenance: Codable, Sendable, Equatable {
    public let voiceID: String
    public let sourceLabel: String
    public let repoID: String?
    public let revision: String?
    public let sourceURL: String?
    public let modelURL: String
    public let licenseName: String
    public let licenseDetails: String
    public let installedAt: Date

    public init(
        voiceID: String,
        sourceLabel: String,
        repoID: String?,
        revision: String?,
        sourceURL: String?,
        modelURL: String,
        licenseName: String,
        licenseDetails: String,
        installedAt: Date = Date()
    ) {
        self.voiceID = voiceID
        self.sourceLabel = sourceLabel
        self.repoID = repoID
        self.revision = revision
        self.sourceURL = sourceURL
        self.modelURL = modelURL
        self.licenseName = licenseName
        self.licenseDetails = licenseDetails
        self.installedAt = installedAt
    }

    public static func from(catalogEntry entry: CatalogVoiceEntry) -> InstalledVoiceProvenance {
        let components = entry.modelURL.pathComponents
        let repoID: String? = components.count >= 3 ? "\(components[1])/\(components[2])" : nil
        let revision: String? = components.count >= 5 && components[3] == "resolve" ? components[4] : nil
        return InstalledVoiceProvenance(
            voiceID: entry.id,
            sourceLabel: entry.sourceLabel,
            repoID: repoID,
            revision: revision,
            sourceURL: entry.modelURL.absoluteString,
            modelURL: entry.modelURL.absoluteString,
            licenseName: entry.licenseName,
            licenseDetails: entry.licenseSummary
        )
    }
}

public enum VoiceInstallState: Equatable, Sendable {
    case notInstalled
    case downloading(progress: Double, receivedBytes: Int64, totalBytes: Int64)
    case verifying
    case installed(modelURL: URL, isLinkedExternal: Bool)
    case failed(message: String)
}

public enum VoiceManagerError: LocalizedError, Sendable, Equatable {
    case acknowledgmentRequired
    case invalidDestination
    case voiceBusyOrNotFound(String)
    case sampleUnavailable

    public var errorDescription: String? {
        switch self {
        case .acknowledgmentRequired:
            return "Confirm that you understand this voice is downloaded separately and has its own license before downloading it."
        case .invalidDestination:
            return "The voice cannot be installed because its name or destination folder is not safe."
        case let .voiceBusyOrNotFound(id):
            return "The voice \(id) is downloading or is not installed."
        case .sampleUnavailable:
            return "This voice has no online sample."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .acknowledgmentRequired: return "Tick the acknowledgment checkbox, then download again."
        case .invalidDestination: return "Choose a regular models folder outside any .app bundle in Settings."
        case .voiceBusyOrNotFound: return "Wait for the download to finish or cancel it, then try again."
        case .sampleUnavailable: return "Download the voice to hear it locally."
        }
    }
}

// MARK: - Manager

@MainActor
public final class VoiceManager: ObservableObject {
    public var modelsDirectory: URL {
        didSet { refreshInstalledStates() }
    }

    public let catalog: [CatalogVoiceEntry]
    @Published public private(set) var states: [String: VoiceInstallState] = [:]

    public var onVoicesChanged: (@MainActor () -> Void)?
    public var onBeforeRemoveVoice: (@MainActor (String) -> Void)?
    public var onUnlinkExternalVoice: (@MainActor (String) -> Void)?

    private let additionalSearchDirectories: @Sendable () -> [URL]
    private let linkedModelURLs: @Sendable () -> [URL]
    private let transport: any VoiceDownloadTransport
    private var tasks: [String: Task<Void, Never>] = [:]
    private var generations: [String: UUID] = [:]
    private var stagingLocations: [UUID: (destinationRoot: URL, stagingDir: URL)] = [:]

    private static let onlineSampleMaxBytes = 10 * 1024 * 1024
    private static let provenanceMaxBytes = 256 * 1024

    public init(
        modelsDirectory: URL,
        additionalSearchDirectories: @escaping @Sendable () -> [URL] = { [] },
        linkedModelURLs: @escaping @Sendable () -> [URL] = { [] },
        catalog: [CatalogVoiceEntry] = CuratedVoiceCatalog.allVoices,
        transport: any VoiceDownloadTransport = URLSessionVoiceDownloadTransport()
    ) {
        self.modelsDirectory = modelsDirectory
        self.additionalSearchDirectories = additionalSearchDirectories
        self.linkedModelURLs = linkedModelURLs
        self.catalog = catalog
        self.transport = transport
        refreshInstalledStates()
    }

    // MARK: Discovery & provenance

    /// Reads the saved provenance sidecar for a managed voice, if present and valid.
    public func provenance(for voiceID: String) -> InstalledVoiceProvenance? {
        guard LocalModelImporter.isSafeFilename(voiceID),
              LocalModelImporter.isRealDirectoryNoFollow(modelsDirectory),
              !LocalModelImporter.isInsideAppBundle(modelsDirectory)
        else { return nil }
        let fileURL = modelsDirectory.appendingPathComponent("\(voiceID).provenance.json")
        guard let data = try? LocalModelImporter.readBoundedRegularFile(
            at: fileURL, maxBytes: Self.provenanceMaxBytes, allowSymlink: false
        ) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(InstalledVoiceProvenance.self, from: data)
    }

    /// Re-scans managed, additional, and linked locations. Active downloads and verifications are never overwritten.
    public func refreshInstalledStates() {
        var found: [String: VoiceInstallState] = [:]

        // Lowest priority first; later writes win. Managed beats additional beats linked.
        for url in linkedModelURLs() {
            guard let validated = try? LocalModelImporter.validateExistingLocalModel(modelURL: url, configURL: nil) else {
                continue
            }
            found[validated.voiceID] = .installed(modelURL: url, isLinkedExternal: true)
        }
        for directory in additionalSearchDirectories() {
            for (id, url) in Self.scanVoices(in: directory) {
                found[id] = .installed(modelURL: url, isLinkedExternal: true)
            }
        }
        for (id, url) in Self.scanVoices(in: modelsDirectory) {
            found[id] = .installed(modelURL: url, isLinkedExternal: false)
        }

        var updated = states
        for (id, state) in found {
            switch updated[id] {
            case .downloading?, .verifying?: continue
            default: updated[id] = state
            }
        }
        let catalogIDs = Set(catalog.map(\.id))
        for id in Array(updated.keys) where found[id] == nil {
            switch updated[id] {
            case .installed?:
                if catalogIDs.contains(id) { updated[id] = .notInstalled } else { updated[id] = nil }
            default: break
            }
        }
        for id in catalogIDs where updated[id] == nil { updated[id] = .notInstalled }

        if updated != states { states = updated }
    }

    /// Returns `voiceID → .onnx URL` for every valid regular `.onnx` + `.onnx.json` pair in `directory`.
    private static func scanVoices(in directory: URL) -> [String: URL] {
        guard LocalModelImporter.isRealDirectoryNoFollow(directory),
              !LocalModelImporter.isInsideAppBundle(directory),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [:] }
        var result: [String: URL] = [:]
        for name in names where !name.hasPrefix(".") && name.lowercased().hasSuffix(".onnx") {
            guard LocalModelImporter.isSafeFilename(name) else { continue }
            let model = directory.appendingPathComponent(name)
            let config = directory.appendingPathComponent("\(name).json")
            guard LocalModelImporter.isRegularFileNoFollow(model),
                  LocalModelImporter.isRegularFileNoFollow(config),
                  let configData = try? LocalModelImporter.readBoundedRegularFile(
                      at: config, maxBytes: LocalModelImporter.maxConfigBytes, allowSymlink: false
                  ),
                  (try? LocalModelImporter.validateConfigData(configData)) != nil
            else { continue }
            result[model.deletingPathExtension().lastPathComponent] = model
        }
        return result
    }

    // MARK: Download

    /// Starts a user-initiated download. Refuses immediately unless the user acknowledged the source and license.
    public func downloadVoice(
        _ entry: CatalogVoiceEntry,
        acknowledgedSourceAndLicense: Bool,
        provenance: InstalledVoiceProvenance? = nil
    ) {
        let id = entry.id
        guard acknowledgedSourceAndLicense else {
            states[id] = .failed(message: VoiceManagerError.acknowledgmentRequired.localizedDescription)
            return
        }
        guard LocalModelImporter.isSafeFilename(id) else {
            states[id] = .failed(message: VoiceManagerError.invalidDestination.localizedDescription)
            return
        }
        guard tasks[id] == nil else { return }

        let generation = UUID()
        let destinationDirectory = modelsDirectory
        let stagingRoot = destinationDirectory.appendingPathComponent(".staging", isDirectory: true)
        let staging = stagingRoot.appendingPathComponent("\(id)-\(generation.uuidString)", isDirectory: true)
        let effectiveProvenance = provenance ?? InstalledVoiceProvenance.from(catalogEntry: entry)
        generations[id] = generation
        stagingLocations[generation] = (destinationDirectory, staging)
        states[id] = .downloading(progress: 0, receivedBytes: 0, totalBytes: entry.approximateSizeBytes)
        tasks[id] = Task { [weak self] in
            await self?.performDownload(
                entry,
                destinationDirectory: destinationDirectory,
                staging: staging,
                provenance: effectiveProvenance,
                generation: generation
            )
        }
    }

    /// Waits for an in-flight download of `voiceID` to finish. Returns immediately if none is active.
    public func waitForDownload(voiceID: String) async {
        await tasks[voiceID]?.value
    }

    /// Test/inspection helper for the unique per-attempt staging folder of an active download.
    func activeStagingDirectory(for voiceID: String) -> URL? {
        guard let generation = generations[voiceID] else { return nil }
        return stagingLocations[generation]?.stagingDir
    }

    private func isCurrent(_ id: String, _ generation: UUID) -> Bool {
        generations[id] == generation
    }

    private func applyProgress(id: String, generation: UUID, received: Int64, expected: Int64, fallbackTotal: Int64) {
        guard isCurrent(id, generation), case let .downloading(_, previous, _) = states[id], received >= previous else { return }
        let total = expected > 0 ? expected : max(fallbackTotal, received)
        let fraction = total > 0 ? min(1, Double(received) / Double(total)) : 0
        states[id] = .downloading(progress: fraction, receivedBytes: received, totalBytes: total)
    }

    private func performDownload(
        _ entry: CatalogVoiceEntry,
        destinationDirectory: URL,
        staging: URL,
        provenance: InstalledVoiceProvenance,
        generation: UUID
    ) async {
        let id = entry.id
        let fm = FileManager.default
        let stagingRoot = destinationDirectory.appendingPathComponent(".staging", isDirectory: true)
        let approximateSize = entry.approximateSizeBytes

        defer {
            cleanupStaging(destinationRoot: destinationDirectory, stagingDir: staging)
            stagingLocations[generation] = nil
        }

        do {
            try LocalModelImporter.ensureSafeManagedDirectory(destinationDirectory)
            try LocalModelImporter.ensureSafeManagedDirectory(stagingRoot)
            if LocalModelImporter.entryExistsNoFollow(staging) {
                throw VoiceManagerError.invalidDestination
            }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            guard LocalModelImporter.isRealDirectoryNoFollow(staging) else {
                throw VoiceManagerError.invalidDestination
            }

            let stagedModel = staging.appendingPathComponent("\(id).onnx")
            let stagedConfig = staging.appendingPathComponent("\(id).onnx.json")
            let stagedCard = staging.appendingPathComponent("\(id).MODEL_CARD.md")
            let stagedProvenance = staging.appendingPathComponent("\(id).provenance.json")

            try await transport.downloadFile(from: entry.modelURL, to: stagedModel) { [weak self] received, expected in
                Task { @MainActor in
                    self?.applyProgress(
                        id: id, generation: generation, received: received, expected: expected,
                        fallbackTotal: approximateSize)
                }
            }
            await Task.yield()
            try checkStillCurrent(id, generation)

            try await transport.downloadFile(from: entry.configURL, to: stagedConfig) { _, _ in }
            try checkStillCurrent(id, generation)

            do {
                try await transport.downloadFile(from: entry.modelCardURL, to: stagedCard) { _, _ in }
                if (try? LocalModelImporter.readBoundedRegularFile(
                    at: stagedCard, maxBytes: LocalModelImporter.maxModelCardBytes, allowSymlink: false
                )) == nil {
                    _ = Darwin.unlink(stagedCard.path)
                }
            } catch {
                try checkStillCurrent(id, generation)
                _ = Darwin.unlink(stagedCard.path)
            }
            try checkStillCurrent(id, generation)

            states[id] = .verifying
            _ = try LocalModelImporter.validate(modelURL: stagedModel, configURL: stagedConfig, requireNoFollow: true)
            try checkStillCurrent(id, generation)

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let provenanceData = try encoder.encode(provenance)
            try provenanceData.write(to: stagedProvenance, options: [.atomic])

            // Commit config, card, provenance, and weights as one rollback-capable transaction.
            var pairs: [(staged: URL, destination: URL)] = [
                (stagedConfig, destinationDirectory.appendingPathComponent("\(id).onnx.json")),
            ]
            if LocalModelImporter.isRegularFileNoFollow(stagedCard) {
                pairs.append((stagedCard, destinationDirectory.appendingPathComponent("\(id).MODEL_CARD.md")))
            }
            pairs.append((stagedProvenance, destinationDirectory.appendingPathComponent("\(id).provenance.json")))
            pairs.append((stagedModel, destinationDirectory.appendingPathComponent("\(id).onnx")))

            let backup = staging.appendingPathComponent("backup", isDirectory: true)
            try LocalModelImporter.commitStagedFiles(pairs, in: destinationDirectory, backupDirectory: backup)

            tasks[id] = nil
            generations[id] = nil
            states[id] = .notInstalled
            refreshInstalledStates()
            onVoicesChanged?()
        } catch {
            guard isCurrent(id, generation) else { return }
            tasks[id] = nil
            generations[id] = nil
            states[id] = .failed(message: error.localizedDescription)
        }
    }

    private func checkStillCurrent(_ id: String, _ generation: UUID) throws {
        try Task.checkCancellation()
        guard isCurrent(id, generation) else { throw CancellationError() }
    }

    private func cleanupStaging(destinationRoot: URL, stagingDir: URL) {
        let fm = FileManager.default
        let stagingRoot = destinationRoot.appendingPathComponent(".staging", isDirectory: true)
        guard !LocalModelImporter.isInsideAppBundle(destinationRoot),
              LocalModelImporter.isRealDirectoryNoFollow(stagingRoot),
              stagingDir.deletingLastPathComponent().standardizedFileURL == stagingRoot.standardizedFileURL
        else { return }
        if LocalModelImporter.isRealDirectoryNoFollow(stagingDir) {
            try? fm.removeItem(at: stagingDir)
        }
        if let remaining = try? fm.contentsOfDirectory(atPath: stagingRoot.path), remaining.isEmpty,
           LocalModelImporter.isRealDirectoryNoFollow(stagingRoot) {
            try? fm.removeItem(at: stagingRoot)
        }
    }

    public func cancelDownload(voiceID: String) {
        let previousGeneration = generations[voiceID]
        tasks[voiceID]?.cancel()
        tasks[voiceID] = nil
        generations[voiceID] = nil
        if let previousGeneration, let location = stagingLocations[previousGeneration] {
            cleanupStaging(destinationRoot: location.destinationRoot, stagingDir: location.stagingDir)
            stagingLocations[previousGeneration] = nil
        }
        switch states[voiceID] {
        case .downloading?, .verifying?, .failed?: states[voiceID] = .notInstalled
        default: break
        }
        refreshInstalledStates()
    }

    public func retryDownload(
        _ entry: CatalogVoiceEntry,
        acknowledgedSourceAndLicense: Bool,
        provenance: InstalledVoiceProvenance? = nil
    ) {
        cancelDownload(voiceID: entry.id)
        downloadVoice(entry, acknowledgedSourceAndLicense: acknowledgedSourceAndLicense, provenance: provenance)
    }

    /// Call on app shutdown.
    public func cancelAllDownloads() {
        for id in Array(tasks.keys) { cancelDownload(voiceID: id) }
    }

    // MARK: Removal

    /// Deletes regular voice files from the managed folder, or unlinks an externally linked voice without touching disk.
    /// Decision is strictly based on the installed state record; directories and symlinks are never recursively deleted.
    public func removeVoice(id: String, expectedLinked: Bool? = nil) throws {
        guard LocalModelImporter.isSafeFilename(id) else { throw VoiceManagerError.invalidDestination }
        guard case let .installed(modelURL, isLinkedExternal)? = states[id] else {
            throw VoiceManagerError.voiceBusyOrNotFound(id)
        }
        if let expectedLinked, expectedLinked != isLinkedExternal {
            throw VoiceManagerError.voiceBusyOrNotFound(id)
        }

        if isLinkedExternal {
            onBeforeRemoveVoice?(id)
            onUnlinkExternalVoice?(id)
        } else {
            try LocalModelImporter.ensureSafeManagedDirectory(modelsDirectory)
            let expectedModel = modelsDirectory.appendingPathComponent("\(id).onnx")
            guard modelURL.standardizedFileURL == expectedModel.standardizedFileURL,
                  LocalModelImporter.isRegularFileNoFollow(expectedModel)
            else {
                throw VoiceManagerError.voiceBusyOrNotFound(id)
            }
            onBeforeRemoveVoice?(id)
            let managedNames = [
                "\(id).onnx",
                "\(id).onnx.json",
                "\(id).MODEL_CARD.md",
                "\(id).provenance.json",
            ]
            for name in managedNames {
                let target = modelsDirectory.appendingPathComponent(name)
                if LocalModelImporter.isRegularFileNoFollow(target) {
                    _ = Darwin.unlink(target.path)
                }
            }
        }
        refreshInstalledStates()
        onVoicesChanged?()
    }

    // MARK: Online sample

    /// Explicit, user-initiated fetch of a short sample clip.
    public func previewOnlineSample(for entry: CatalogVoiceEntry) async throws -> Data {
        guard let url = entry.sampleAudioURL else { throw VoiceManagerError.sampleUnavailable }
        return try await transport.fetchData(from: url, maxBytes: Self.onlineSampleMaxBytes, policy: .huggingFaceCDN)
    }
}

// MARK: - Sample playback

/// Lightweight output-only player for downloaded sample clips.
@MainActor
public final class SampleAudioPlayer {
    private var player: AVAudioPlayer?

    public init() {}

    public var isPlaying: Bool { player?.isPlaying ?? false }

    public func play(data: Data) throws {
        stop()
        let newPlayer = try AVAudioPlayer(data: data)
        newPlayer.prepareToPlay()
        newPlayer.play()
        player = newPlayer
    }

    public func stop() {
        player?.stop()
        player = nil
    }
}
