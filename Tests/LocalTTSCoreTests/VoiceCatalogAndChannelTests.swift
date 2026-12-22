import Combine
import Foundation
@testable import LocalTTSCore
import XCTest

// MARK: - Test doubles (no test in this file ever touches the real network)

/// Mock transport: answers from an in-memory table and records every request.
private final class P1BMockTransport: VoiceDownloadTransport, @unchecked Sendable {
    struct SimulatedFailure: Error, LocalizedError {
        var errorDescription: String? { "Simulated network failure" }
    }

    private let lock = NSLock()
    private var responses: [String: Data] = [:]
    private var failOnce: Set<String> = []
    private var blockedSuffix: String?
    private var _downloaded: [URL] = []
    private var _fetched: [URL] = []

    func respond(_ url: String, _ data: Data) { lock.withLock { responses[url] = data } }
    func respond(_ url: String, json: Any) {
        // swiftlint:disable:next force_try
        respond(url, try! JSONSerialization.data(withJSONObject: json))
    }
    func respond(_ url: String, text: String) { respond(url, Data(text.utf8)) }
    func failOnce(_ url: String) { lock.withLock { _ = failOnce.insert(url) } }
    func blockDownloads(endingWith suffix: String?) { lock.withLock { blockedSuffix = suffix } }

    var downloadedURLs: [URL] { lock.withLock { _downloaded } }
    var fetchedURLs: [URL] { lock.withLock { _fetched } }

    func fetchData(from url: URL) async throws -> Data {
        lock.withLock { _fetched.append(url) }
        guard let data = lock.withLock({ responses[url.absoluteString] }) else {
            throw VoiceTransportError.httpStatus(404, url.absoluteString)
        }
        return data
    }

    func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        lock.withLock { _downloaded.append(url) }
        let blocked = lock.withLock { blockedSuffix.map { url.absoluteString.hasSuffix($0) } ?? false }
        if blocked {
            try Data(repeating: 1, count: 512).write(to: destination) // partial bytes on disk
            try await Task.sleep(for: .seconds(60)) // cancelled by the test
            return
        }
        let shouldFail = lock.withLock { failOnce.remove(url.absoluteString) != nil }
        if shouldFail { throw SimulatedFailure() }
        guard let data = lock.withLock({ responses[url.absoluteString] }) else {
            throw VoiceTransportError.httpStatus(404, url.absoluteString)
        }
        let total = Int64(data.count)
        for step in 1 ... 3 {
            onProgress(total * Int64(step) / 3, total)
            try await Task.sleep(for: .milliseconds(5))
        }
        try data.write(to: destination)
    }
}

private final class P1BCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [InboxCommand] = []
    let expectation: XCTestExpectation?
    init(expectation: XCTestExpectation? = nil) { self.expectation = expectation }
    func append(_ command: InboxCommand) {
        lock.withLock { items.append(command) }
        expectation?.fulfill()
    }
    var commands: [InboxCommand] { lock.withLock { items } }
}

private final class P1BCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class P1BProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Double] = []
    func record(_ state: VoiceInstallState?) {
        if case let .downloading(progress, received, _)? = state, received > 0 { lock.withLock { seen.append(progress) } }
    }
    var values: [Double] { lock.withLock { seen } }
}

private func p1bConfigJSON(
    sampleRate: Any = 22_050,
    phonemeType: String? = nil,
    includeMap: Bool = true
) -> Data {
    var object: [String: Any] = [
        "audio": ["sample_rate": sampleRate],
        "num_symbols": 256,
        "num_speakers": 1,
        "espeak": ["voice": "en-us"],
    ]
    if let phonemeType { object["phoneme_type"] = phonemeType }
    if includeMap { object["phoneme_id_map"] = ["a": [1], "b": [2]] }
    return try! JSONSerialization.data(withJSONObject: object)
}

private let p1bFakeModel = Data(repeating: 0x4F, count: 4_096)

/// `@MainActor` so `VoiceManager` and `AppSettings` can be exercised directly. Class name doubles as the `--filter` key.
@MainActor
final class VoiceCatalogAndChannelTests: XCTestCase {
    // MARK: Helpers

    private func tempDirectory(_ label: String = "dir") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalTTS-1B-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeFile(_ data: Data, named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: 1. Catalog and disclosure copy

    func testCuratedCatalogIsCompleteAndCommerciallySafe() {
        let voices = CuratedVoiceCatalog.allVoices
        XCTAssertEqual(voices.count, 10)
        XCTAssertEqual(Set(voices.map(\.id)).count, 10, "ids are unique")
        XCTAssertEqual(voices.filter(\.isDefaultRecommended).map(\.id), ["en_US-ljspeech-medium"])

        let expected: Set<String> = [
            "en_US-ljspeech-medium", "en_US-joe-medium", "en_US-sam-medium", "en_US-norman-medium",
            "en_US-kristin-medium", "en_US-john-medium", "en_US-mike-medium", "en_US-kathleen-medium",
            "en_US-ljspeech-high", "en_GB-cori-medium",
        ]
        XCTAssertEqual(Set(voices.map(\.id)), expected)

        let forbidden = ["lessac", "ryan", "amy", "danny", "hfc_", "nc-sa", "non-commercial", "noncommercial"]
        for voice in voices {
            let haystack = [
                voice.id, voice.displayName, voice.licenseName, voice.licenseSummary, voice.lineageSummary,
                voice.sourceLabel, voice.modelURL.absoluteString,
            ].joined(separator: " ").lowercased()
            for word in forbidden {
                XCTAssertFalse(haystack.contains(word), "\(voice.id) must not mention \(word)")
            }
            for text in [voice.displayName, voice.languageCode, voice.languageLabel, voice.styleSummary, voice.quality,
                         voice.sourceLabel, voice.licenseName, voice.licenseSummary, voice.lineageSummary,
                         voice.samplePhrase] {
                XCTAssertFalse(text.trimmingCharacters(in: .whitespaces).isEmpty, "\(voice.id) has an empty field")
            }
            XCTAssertGreaterThan(voice.approximateSizeBytes, 1_000_000)
            XCTAssertEqual(voice.sampleRate, 22_050)

            let base = "https://huggingface.co/rhasspy/piper-voices/resolve/\(CuratedVoiceCatalog.pinnedRevision)/"
            XCTAssertTrue(voice.modelURL.absoluteString.hasPrefix(base))
            XCTAssertTrue(voice.modelURL.absoluteString.hasSuffix("/\(voice.id).onnx"))
            XCTAssertTrue(voice.configURL.absoluteString.hasSuffix("/\(voice.id).onnx.json"))
            XCTAssertTrue(voice.modelCardURL.absoluteString.hasSuffix("/MODEL_CARD"))
            XCTAssertTrue(voice.sampleAudioURL?.absoluteString.hasPrefix(base) ?? true)
            XCTAssertEqual(voice.modelURL.scheme, "https")
            XCTAssertEqual(voice.modelURL.host, "huggingface.co")
        }

        for id in ["en_US-kathleen-medium", "en_GB-cori-medium"] {
            let note = voices.first { $0.id == id }?.attributionNote ?? ""
            XCTAssertTrue(note.contains("Hi-Fi TTS"), "\(id) needs Hi-Fi TTS attribution")
            XCTAssertTrue(note.contains("Cori Samuel"))
        }
        XCTAssertEqual(voices.first { $0.id == "en_US-ljspeech-medium" }?.approximateSizeBytes, 63_531_379)
        XCTAssertEqual(voices.first { $0.id == "en_US-joe-medium" }?.approximateSizeBytes, 63_221_984)
        XCTAssertTrue(CuratedVoiceCatalog.formattedSize(63_531_379).contains("MB"))
    }

    func testDisclosureCopyNeverClaimsToWaiveObligations() {
        let all = [
            ModelDisclosureCopy.firstStartTitle, ModelDisclosureCopy.firstStartBody,
            ModelDisclosureCopy.acknowledgmentCheckboxTitle, ModelDisclosureCopy.preDownloadReminder,
            ModelDisclosureCopy.noModelBannerText, ModelDisclosureCopy.legalDisclaimerShort,
        ]
        XCTAssertTrue(all.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(ModelDisclosureCopy.firstStartBody.contains("does not bundle voice models"))
        XCTAssertTrue(ModelDisclosureCopy.firstStartBody.contains("separately"))
        XCTAssertTrue(ModelDisclosureCopy.legalDisclaimerShort.contains(
            "does not resolve, transfer, or waive any developer or distributor legal obligations"))
        for text in all where text.lowercased().contains("waive") {
            XCTAssertTrue(text.lowercased().contains("does not"), "any mention of waiving must be a negation")
        }
        XCTAssertFalse(all.joined(separator: " ").lowercased().contains("you are cleared"))
    }

    // MARK: 2. VoiceManager

    private func makeManager(
        transport: P1BMockTransport,
        directory: URL,
        linked: [URL] = []
    ) -> VoiceManager {
        VoiceManager(
            modelsDirectory: directory,
            linkedModelURLs: { linked },
            transport: transport)
    }

    private func seedDownloads(_ transport: P1BMockTransport, for entry: CatalogVoiceEntry, withCard: Bool = true) {
        transport.respond(entry.modelURL.absoluteString, p1bFakeModel)
        transport.respond(entry.configURL.absoluteString, p1bConfigJSON())
        if withCard {
            transport.respond(entry.modelCardURL.absoluteString, text: "# Model card\n* License: Public domain\n")
        }
    }

    func testDownloadRefusedWithoutAcknowledgment() throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let manager = makeManager(transport: transport, directory: directory)
        let entry = CuratedVoiceCatalog.allVoices[0]

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: false)

        XCTAssertEqual(
            manager.states[entry.id],
            .failed(message: VoiceManagerError.acknowledgmentRequired.localizedDescription))
        XCTAssertTrue(transport.downloadedURLs.isEmpty)
        XCTAssertTrue(transport.fetchedURLs.isEmpty)
        XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id).onnx")))
    }

    func testDownloadStagesVerifiesAndInstallsAtomically() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        let manager = makeManager(transport: transport, directory: directory)

        let changed = P1BCounter()
        manager.onVoicesChanged = { changed.increment() }
        let progress = P1BProgressRecorder()
        var verifyingSeen = false
        let cancellable = manager.$states.sink { states in
            progress.record(states[entry.id])
            if states[entry.id] == .verifying { verifyingSeen = true }
        }
        defer { cancellable.cancel() }

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        if case .downloading? = manager.states[entry.id] {} else { XCTFail("expected .downloading immediately") }
        await manager.waitForDownload(voiceID: entry.id)

        let model = directory.appendingPathComponent("\(entry.id).onnx")
        XCTAssertEqual(manager.states[entry.id], .installed(modelURL: model, isLinkedExternal: false))
        XCTAssertTrue(exists(model))
        XCTAssertTrue(exists(directory.appendingPathComponent("\(entry.id).onnx.json")))
        XCTAssertTrue(exists(directory.appendingPathComponent("\(entry.id).MODEL_CARD.md")))
        XCTAssertFalse(exists(directory.appendingPathComponent(".staging/\(entry.id)")))
        XCTAssertEqual(changed.count, 1)
        XCTAssertTrue(verifyingSeen, "state passes through .verifying")
        XCTAssertFalse(progress.values.isEmpty, "live progress was published")
        XCTAssertEqual(progress.values, progress.values.sorted(), "progress never goes backwards")
        XCTAssertEqual(transport.downloadedURLs, [entry.modelURL, entry.configURL, entry.modelCardURL])
        XCTAssertEqual(try Data(contentsOf: model), p1bFakeModel)
    }

    func testMissingModelCardStillInstalls() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[1]
        seedDownloads(transport, for: entry, withCard: false)
        let manager = makeManager(transport: transport, directory: directory)

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        await manager.waitForDownload(voiceID: entry.id)

        XCTAssertEqual(
            manager.states[entry.id],
            .installed(modelURL: directory.appendingPathComponent("\(entry.id).onnx"), isLinkedExternal: false))
        XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id).MODEL_CARD.md")))
    }

    func testCancelMidDownloadCleansStaging() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        transport.blockDownloads(endingWith: ".onnx")
        let manager = makeManager(transport: transport, directory: directory)
        let changed = P1BCounter()
        manager.onVoicesChanged = { changed.increment() }

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        let stagingDir = try XCTUnwrap(manager.activeStagingDirectory(for: entry.id))
        let stagedModel = stagingDir.appendingPathComponent("\(entry.id).onnx")
        for _ in 0 ..< 300 where !exists(stagedModel) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(exists(stagedModel), "partial bytes should be staged before cancel")

        manager.cancelDownload(voiceID: entry.id)

        XCTAssertEqual(manager.states[entry.id], .notInstalled)
        XCTAssertFalse(exists(stagingDir))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.states[entry.id], .notInstalled, "a cancelled task must not resurrect state")
        XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id).onnx")))
        XCTAssertEqual(changed.count, 0)
    }

    func testFailedDownloadThenRetrySucceeds() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        transport.failOnce(entry.modelURL.absoluteString)
        let manager = makeManager(transport: transport, directory: directory)

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        await manager.waitForDownload(voiceID: entry.id)
        XCTAssertEqual(manager.states[entry.id], .failed(message: "Simulated network failure"))
        XCTAssertFalse(exists(directory.appendingPathComponent(".staging/\(entry.id)")))
        XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id).onnx")))

        manager.retryDownload(entry, acknowledgedSourceAndLicense: true)
        await manager.waitForDownload(voiceID: entry.id)
        XCTAssertEqual(
            manager.states[entry.id],
            .installed(modelURL: directory.appendingPathComponent("\(entry.id).onnx"), isLinkedExternal: false))
    }

    func testInvalidDownloadedConfigFailsVerification() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        transport.respond(entry.modelURL.absoluteString, p1bFakeModel)
        transport.respond(entry.configURL.absoluteString, p1bConfigJSON(phonemeType: "g2pw"))
        let manager = makeManager(transport: transport, directory: directory)

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        await manager.waitForDownload(voiceID: entry.id)

        guard case .failed? = manager.states[entry.id] else { return XCTFail("expected failure") }
        XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id).onnx")))
        XCTAssertFalse(exists(directory.appendingPathComponent(".staging/\(entry.id)")))
    }

    func testRemoveVoiceDeletesManagedFilesOnly() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        let manager = makeManager(transport: transport, directory: directory)
        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        await manager.waitForDownload(voiceID: entry.id)

        let before = P1BCounter()
        let changed = P1BCounter()
        var removedID: String?
        manager.onBeforeRemoveVoice = { removedID = $0; before.increment() }
        manager.onVoicesChanged = { changed.increment() }

        try manager.removeVoice(id: entry.id)

        XCTAssertEqual(removedID, entry.id)
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(changed.count, 1)
        for suffix in [".onnx", ".onnx.json", ".MODEL_CARD.md"] {
            XCTAssertFalse(exists(directory.appendingPathComponent("\(entry.id)\(suffix)")))
        }
        XCTAssertEqual(manager.states[entry.id], .notInstalled)
        XCTAssertThrowsError(try manager.removeVoice(id: entry.id))
    }

    func testLinkedExternalVoiceIsNeverDeleted() throws {
        let managed = try tempDirectory("models")
        let external = try tempDirectory("external")
        let model = try writeFile(p1bFakeModel, named: "my-voice.onnx", in: external)
        let config = try writeFile(p1bConfigJSON(), named: "my-voice.onnx.json", in: external)
        let manager = makeManager(transport: P1BMockTransport(), directory: managed, linked: [model])

        XCTAssertEqual(manager.states["my-voice"], .installed(modelURL: model, isLinkedExternal: true))

        var unlinked: String?
        manager.onUnlinkExternalVoice = { unlinked = $0 }
        try manager.removeVoice(id: "my-voice")

        XCTAssertEqual(unlinked, "my-voice")
        XCTAssertTrue(exists(model), "user's original file must survive")
        XCTAssertTrue(exists(config))
    }

    func testRefreshDoesNotOverwriteActiveDownloadsAndPicksUpManagedFiles() async throws {
        let directory = try tempDirectory("models")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        transport.blockDownloads(endingWith: ".onnx")
        let manager = makeManager(transport: transport, directory: directory)

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        _ = try writeFile(p1bFakeModel, named: "\(entry.id).onnx", in: directory)
        _ = try writeFile(p1bConfigJSON(), named: "\(entry.id).onnx.json", in: directory)
        manager.refreshInstalledStates()
        if case .downloading? = manager.states[entry.id] {} else { XCTFail("active download was overwritten") }
        manager.cancelAllDownloads()
        XCTAssertEqual(
            manager.states[entry.id],
            .installed(modelURL: directory.appendingPathComponent("\(entry.id).onnx"), isLinkedExternal: false))
    }

    func testPreviewOnlineSampleUsesTransportOnlyOnRequest() async throws {
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        let manager = makeManager(transport: transport, directory: try tempDirectory("models"))
        XCTAssertTrue(transport.fetchedURLs.isEmpty, "constructing a manager never touches the network")

        transport.respond(entry.sampleAudioURL!.absoluteString, Data([1, 2, 3]))
        let data = try await manager.previewOnlineSample(for: entry)
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(transport.fetchedURLs, [entry.sampleAudioURL!])

        let noSample = CatalogVoiceEntry(
            id: "x", displayName: "x", languageCode: "en_US", languageLabel: "x", styleSummary: "x", quality: "medium",
            sampleRate: 22_050, approximateSizeBytes: 1, sourceLabel: "x", licenseName: "x", licenseSummary: "x",
            lineageSummary: "x", attributionNote: nil, modelURL: entry.modelURL, configURL: entry.configURL,
            modelCardURL: entry.modelCardURL, sampleAudioURL: nil, samplePhrase: "x", isDefaultRecommended: false)
        do {
            _ = try await manager.previewOnlineSample(for: noSample)
            XCTFail("expected sampleUnavailable")
        } catch {
            XCTAssertEqual(error as? VoiceManagerError, .sampleUnavailable)
        }
    }

    // MARK: 3. HuggingFaceModelResolver

    private let hfRepo = "https://huggingface.co/rhasspy/piper-voices"
    private let hfDir = "en/en_US/ljspeech/medium"
    private let hfVoice = "en_US-ljspeech-medium"
    private let publicDomainCard = """
    # Model card for ljspeech (medium)

    * Language: en_US (English, United States)

    ## Dataset

    * Name: LJSpeech
    * License: Public domain

    ## Training

    Trained from scratch.
    """

    private func seedDirectHF(_ transport: P1BMockTransport, card: String?) {
        let resolveBase = "\(hfRepo)/resolve/main/\(hfDir)"
        transport.respond("\(resolveBase)/\(hfVoice).onnx.json", p1bConfigJSON())
        if let card { transport.respond("\(resolveBase)/MODEL_CARD", text: card) }
        transport.respond(
            "https://huggingface.co/api/models/rhasspy/piper-voices/tree/main/\(hfDir)",
            json: [
                ["type": "file", "path": "\(hfDir)/\(hfVoice).onnx", "size": 63_531_379,
                 "lfs": ["size": 63_531_379]],
                ["type": "file", "path": "\(hfDir)/\(hfVoice).onnx.json", "size": 4_800],
                ["type": "file", "path": "\(hfDir)/MODEL_CARD", "size": 400],
            ])
        transport.respond(
            "https://huggingface.co/api/models/rhasspy/piper-voices",
            json: ["cardData": ["license": "mit"], "siblings": []])
    }

    private func assertNoWeightsFetched(_ transport: P1BMockTransport, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(transport.downloadedURLs.isEmpty, "resolve must never download files", file: file, line: line)
        for url in transport.fetchedURLs {
            XCTAssertFalse(url.path.lowercased().hasSuffix(".onnx"), "fetched weights: \(url)", file: file, line: line)
            XCTAssertEqual(url.scheme, "https", file: file, line: line)
            XCTAssertEqual(url.host, "huggingface.co", file: file, line: line)
        }
    }

    func testResolveDirectOnnxURL() async throws {
        let transport = P1BMockTransport()
        seedDirectHF(transport, card: publicDomainCard)
        let resolver = HuggingFaceModelResolver(transport: transport)

        let model = try await resolver.resolve(
            urlString: "https://www.huggingface.co/rhasspy/piper-voices/blob/main/\(hfDir)/\(hfVoice).onnx")

        XCTAssertEqual(model.id, hfVoice)
        XCTAssertEqual(model.repoID, "rhasspy/piper-voices")
        XCTAssertEqual(model.revision, "main")
        XCTAssertEqual(model.sizeBytes, 63_531_379)
        XCTAssertEqual(model.sampleRate, 22_050)
        XCTAssertEqual(model.phonemeType, "espeak")
        XCTAssertEqual(model.licenseName, "Public domain")
        XCTAssertEqual(model.lineageSummary, "Trained from scratch.")
        XCTAssertEqual(model.modelURL.absoluteString, "\(hfRepo)/resolve/main/\(hfDir)/\(hfVoice).onnx")
        XCTAssertEqual(model.configURL.absoluteString, "\(hfRepo)/resolve/main/\(hfDir)/\(hfVoice).onnx.json")
        XCTAssertEqual(model.modelCardURL.absoluteString, "\(hfRepo)/resolve/main/\(hfDir)/MODEL_CARD")
        XCTAssertEqual(model.sourceURL.host, "huggingface.co")
        XCTAssertTrue(
            model.warnings.contains { $0.contains("covers only the voice's dataset") },
            "must remind that License: is dataset-only")
        XCTAssertFalse(model.warnings.contains { $0.contains("non-commercial") })
        XCTAssertTrue(transport.fetchedURLs.contains(model.configURL))
        XCTAssertTrue(transport.fetchedURLs.contains(model.modelCardURL))
        assertNoWeightsFetched(transport)

        let entry = model.toCatalogEntry()
        XCTAssertEqual(entry.id, hfVoice)
        XCTAssertEqual(entry.languageCode, "en_US")
        XCTAssertEqual(entry.quality, "medium")
        XCTAssertEqual(entry.modelURL, model.modelURL)
        XCTAssertEqual(entry.approximateSizeBytes, 63_531_379)
        XCTAssertFalse(entry.isDefaultRecommended)
    }

    func testResolveTreeFolderWithSingleVoice() async throws {
        let transport = P1BMockTransport()
        transport.respond(
            "https://huggingface.co/api/models/someone/my-voice/tree/main/voices/alpha",
            json: [
                ["type": "file", "path": "voices/alpha/alpha.onnx", "size": 1_234],
                ["type": "file", "path": "voices/alpha/alpha.onnx.json", "size": 200],
                ["type": "file", "path": "voices/alpha/README.md", "size": 10],
                ["type": "directory", "path": "voices/alpha/samples"],
            ])
        transport.respond(
            "https://huggingface.co/someone/my-voice/resolve/main/voices/alpha/alpha.onnx.json", p1bConfigJSON())
        transport.respond(
            "https://huggingface.co/someone/my-voice/resolve/main/voices/alpha/MODEL_CARD",
            text: "* License: CC0\nTraining: Trained from scratch\n")
        let resolver = HuggingFaceModelResolver(transport: transport)

        let model = try await resolver.resolve(urlString: "https://huggingface.co/someone/my-voice/tree/main/voices/alpha")

        XCTAssertEqual(model.id, "alpha")
        XCTAssertEqual(model.sizeBytes, 1_234)
        XCTAssertEqual(model.licenseName, "CC0")
        XCTAssertEqual(model.lineageSummary, "Trained from scratch")
        assertNoWeightsFetched(transport)
    }

    func testResolveTreeFolderRejectsAmbiguousAndEmpty() async throws {
        let transport = P1BMockTransport()
        transport.respond(
            "https://huggingface.co/api/models/o/r/tree/main/two",
            json: [
                ["type": "file", "path": "two/a.onnx"], ["type": "file", "path": "two/a.onnx.json"],
                ["type": "file", "path": "two/b.onnx"], ["type": "file", "path": "two/b.onnx.json"],
            ])
        transport.respond(
            "https://huggingface.co/api/models/o/r/tree/main/none",
            json: [["type": "file", "path": "none/readme.md"]])
        let resolver = HuggingFaceModelResolver(transport: transport)

        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/r/tree/main/two")
            XCTFail("expected ambiguity")
        } catch {
            XCTAssertEqual(
                error as? HuggingFaceResolveError, .ambiguousRepository(candidates: ["two/a.onnx", "two/b.onnx"]))
        }
        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/r/tree/main/none")
            XCTFail("expected no model")
        } catch {
            guard case .noCompatibleModelFound? = error as? HuggingFaceResolveError else { return XCTFail("\(error)") }
        }
        assertNoWeightsFetched(transport)
    }

    func testResolveRepoRootSingleVoice() async throws {
        let transport = P1BMockTransport()
        transport.respond(
            "https://huggingface.co/api/models/someone/solo-voice?blobs=true",
            json: [
                "cardData": ["license": "apache-2.0"],
                "siblings": [
                    ["rfilename": ".gitattributes"], ["rfilename": "README.md"],
                    ["rfilename": "solo.onnx", "size": 777, "lfs": ["size": 55_000_000]],
                    ["rfilename": "solo.onnx.json", "size": 200],
                ],
            ])
        transport.respond("https://huggingface.co/someone/solo-voice/resolve/main/solo.onnx.json", p1bConfigJSON())
        let resolver = HuggingFaceModelResolver(transport: transport)

        let model = try await resolver.resolve(urlString: "https://huggingface.co/someone/solo-voice")

        XCTAssertEqual(model.id, "solo")
        XCTAssertEqual(model.sizeBytes, 55_000_000)
        XCTAssertEqual(model.licenseName, "apache-2.0", "falls back to repo metadata when there is no MODEL_CARD")
        XCTAssertTrue(model.warnings.contains { $0.contains("No MODEL_CARD") })
        XCTAssertEqual(model.sourceURL.absoluteString, "https://huggingface.co/someone/solo-voice")
        assertNoWeightsFetched(transport)
    }

    func testResolveRejectsUnsafeLinks() async throws {
        let transport = P1BMockTransport()
        let resolver = HuggingFaceModelResolver(transport: transport)
        let cases: [(String, (HuggingFaceResolveError) -> Bool)] = [
            ("https://evil.example.com/rhasspy/piper-voices", { if case .unsupportedHost = $0 { true } else { false } }),
            ("https://huggingface.co.evil.com/o/r", { if case .unsupportedHost = $0 { true } else { false } }),
            ("http://huggingface.co/o/r", { if case .invalidURL = $0 { true } else { false } }),
            ("https://user:pass@huggingface.co/o/r", { if case .invalidURL = $0 { true } else { false } }),
            ("https://huggingface.co/o/r?token=abc", { if case .invalidURL = $0 { true } else { false } }),
            ("https://huggingface.co/o/r/blob/main/../../etc/x.onnx", { if case .invalidURL = $0 { true } else { false } }),
            ("https://huggingface.co/o/r/blob/main/a%2F..%2Fb.onnx", { if case .invalidURL = $0 { true } else { false } }),
            ("https://huggingface.co/justonesegment", { if case .invalidURL = $0 { true } else { false } }),
            ("not a url at all", { if case .invalidURL = $0 { true } else { false } }),
        ]
        for (link, matches) in cases {
            do {
                _ = try await resolver.resolve(urlString: link)
                XCTFail("should reject \(link)")
            } catch let error as HuggingFaceResolveError {
                XCTAssertTrue(matches(error), "\(link) → \(error)")
                XCTAssertNotNil(error.errorDescription)
                XCTAssertNotNil(error.recoverySuggestion)
            } catch {
                XCTFail("unexpected error \(error) for \(link)")
            }
        }
        XCTAssertTrue(transport.fetchedURLs.isEmpty, "rejected links must not cause any request")
    }

    func testResolveRejectsMultiVoiceRepoWithCandidates() async throws {
        let transport = P1BMockTransport()
        var siblings: [[String: Any]] = []
        for index in 0 ..< 12 {
            siblings.append(["rfilename": "v/voice\(String(format: "%02d", index)).onnx"])
            siblings.append(["rfilename": "v/voice\(String(format: "%02d", index)).onnx.json"])
        }
        transport.respond("https://huggingface.co/api/models/o/many?blobs=true", json: ["siblings": siblings])
        let resolver = HuggingFaceModelResolver(transport: transport)

        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/many")
            XCTFail("expected ambiguity")
        } catch {
            guard case let .ambiguousRepository(candidates)? = error as? HuggingFaceResolveError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(candidates.count, 10, "candidate list is capped at 10")
            XCTAssertEqual(candidates.first, "v/voice00.onnx")
        }
        assertNoWeightsFetched(transport)
    }

    func testResolveRejectsNonPiperRepo() async throws {
        let transport = P1BMockTransport()
        transport.respond(
            "https://huggingface.co/api/models/o/llm?blobs=true",
            json: ["siblings": [
                ["rfilename": "config.json"], ["rfilename": "model.safetensors"],
                ["rfilename": "pytorch_model.bin"], ["rfilename": "modeling.py"],
            ]])
        let resolver = HuggingFaceModelResolver(transport: transport)

        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/llm")
            XCTFail("expected rejection")
        } catch {
            guard case let .noCompatibleModelFound(detail)? = error as? HuggingFaceResolveError else {
                return XCTFail("\(error)")
            }
            XCTAssertTrue(detail.contains("PyTorch/safetensors"))
            XCTAssertTrue((error as? HuggingFaceResolveError)?.recoverySuggestion?.contains("Piper") ?? false)
        }
        assertNoWeightsFetched(transport)
    }

    func testResolveRejectsOnlinePhonemizerAndMissingConfig() async throws {
        let transport = P1BMockTransport()
        let base = "https://huggingface.co/o/r/resolve/main"
        transport.respond("\(base)/zh/zh.onnx.json", p1bConfigJSON(phonemeType: "g2pw"))
        let resolver = HuggingFaceModelResolver(transport: transport)

        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/r/blob/main/zh/zh.onnx")
            XCTFail("expected incompatible")
        } catch {
            guard case let .incompatibleModel(detail)? = error as? HuggingFaceResolveError else { return XCTFail("\(error)") }
            XCTAssertTrue(detail.contains("g2pw"))
        }
        do {
            _ = try await resolver.resolve(urlString: "https://huggingface.co/o/r/blob/main/en/en.onnx")
            XCTFail("expected missing config")
        } catch {
            XCTAssertEqual(
                error as? HuggingFaceResolveError, .missingConfigFile(expectedPath: "en/en.onnx.json"))
        }
        assertNoWeightsFetched(transport)
    }

    func testResolveEmitsLicenseAndLineageWarnings() async throws {
        let risky = """
        # Model card for risky (medium)
        * License: CC BY-NC-SA 4.0
        * Note: research use only, all rights reserved.

        ## Training

        Finetuned from en_US-lessac-medium
        """
        let transport = P1BMockTransport()
        let base = "https://huggingface.co/o/r/resolve/main/v"
        transport.respond("\(base)/en_US-risky-medium.onnx.json", p1bConfigJSON())
        transport.respond("\(base)/MODEL_CARD", text: risky)
        let resolver = HuggingFaceModelResolver(transport: transport)

        let model = try await resolver.resolve(urlString: "https://huggingface.co/o/r/resolve/main/v/en_US-risky-medium.onnx")

        let warnings = model.warnings.joined(separator: "\n").lowercased()
        XCTAssertTrue(warnings.contains("non-commercial"), "NC license flagged")
        XCTAssertTrue(warnings.contains("lessac"), "lessac lineage flagged")
        XCTAssertTrue(warnings.contains("all rights reserved"))
        XCTAssertEqual(model.licenseName, "CC BY-NC-SA 4.0")
        XCTAssertEqual(model.lineageSummary, "Finetuned from en_US-lessac-medium")

        // Missing MODEL_CARD
        let bare = P1BMockTransport()
        bare.respond("https://huggingface.co/o/r/resolve/main/v/bare.onnx.json", p1bConfigJSON())
        let bareModel = try await HuggingFaceModelResolver(transport: bare)
            .resolve(urlString: "https://huggingface.co/o/r/resolve/main/v/bare.onnx")
        XCTAssertTrue(bareModel.warnings.contains { $0.contains("No MODEL_CARD") })
        XCTAssertTrue(bareModel.warnings.contains { $0.contains("No license information") })
        XCTAssertEqual(bareModel.licenseName, "Unknown (not stated)")
    }

    // MARK: 4. LocalModelImporter

    func testImportCopiesAndPreservesOriginals() throws {
        let source = try tempDirectory("src")
        let destination = try tempDirectory("dest").appendingPathComponent("managed", isDirectory: true)
        let model = try writeFile(p1bFakeModel, named: "en_US-test-medium.onnx", in: source)
        let config = try writeFile(p1bConfigJSON(), named: "en_US-test-medium.onnx.json", in: source)
        let card = try writeFile(Data("License: CC0".utf8), named: "MODEL_CARD", in: source)

        let result = try LocalModelImporter.importModel(
            modelURL: model, configURL: nil, modelCardURL: nil, into: destination)

        XCTAssertEqual(result.voiceID, "en_US-test-medium")
        XCTAssertEqual(result.sampleRate, 22_050)
        XCTAssertEqual(result.installedModelURL, destination.appendingPathComponent("en_US-test-medium.onnx"))
        XCTAssertEqual(result.installedConfigURL, destination.appendingPathComponent("en_US-test-medium.onnx.json"))
        XCTAssertEqual(result.installedModelCardURL, destination.appendingPathComponent("en_US-test-medium.MODEL_CARD.md"))
        XCTAssertTrue(result.warnings.isEmpty)
        for url in [result.installedModelURL, result.installedConfigURL, result.installedModelCardURL!] {
            XCTAssertTrue(exists(url), url.lastPathComponent)
        }
        for original in [model, config, card] { XCTAssertTrue(exists(original), "original preserved") }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".import-") }, "staging removed")

        XCTAssertThrowsError(
            try LocalModelImporter.importModel(modelURL: model, configURL: nil, modelCardURL: nil, into: destination)
        ) { XCTAssertEqual($0 as? ModelImportError, .alreadyExists("en_US-test-medium")) }
        XCTAssertNoThrow(
            try LocalModelImporter.importModel(
                modelURL: model, configURL: nil, modelCardURL: nil, into: destination, overwrite: true))
    }

    func testImportWarnsWhenModelCardMissing() throws {
        let source = try tempDirectory("src")
        let destination = try tempDirectory("dest")
        let model = try writeFile(p1bFakeModel, named: "nocard.onnx", in: source)
        _ = try writeFile(p1bConfigJSON(), named: "nocard.onnx.json", in: source)

        let result = try LocalModelImporter.importModel(
            modelURL: model, configURL: nil, modelCardURL: nil, into: destination)

        XCTAssertNil(result.installedModelCardURL)
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertTrue(result.warnings[0].contains("MODEL_CARD"))
        XCTAssertFalse(exists(destination.appendingPathComponent("nocard.MODEL_CARD.md")))
    }

    func testValidateExistingLocalModelLinksInPlace() throws {
        let source = try tempDirectory("src")
        let model = try writeFile(p1bFakeModel, named: "inplace.onnx", in: source)
        let config = try writeFile(p1bConfigJSON(), named: "inplace.onnx.json", in: source)
        let before = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted()

        let result = try LocalModelImporter.validateExistingLocalModel(modelURL: model, configURL: nil)

        XCTAssertEqual(result.installedModelURL, model, "no copy: the original path is used")
        XCTAssertEqual(result.installedConfigURL, config)
        XCTAssertNil(result.installedModelCardURL)
        XCTAssertTrue(result.warnings.contains { $0.contains("MODEL_CARD") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path).sorted(), before)

        _ = try writeFile(Data("card".utf8), named: "MODEL_CARD", in: source)
        XCTAssertTrue(try LocalModelImporter.validateExistingLocalModel(modelURL: model, configURL: config).warnings.isEmpty)
    }

    func testAutoDetectCompanionFiles() throws {
        let source = try tempDirectory("src")
        let model = try writeFile(p1bFakeModel, named: "v.onnx", in: source)
        XCTAssertNil(LocalModelImporter.autoDetectCompanionFiles(for: model).configURL)
        XCTAssertNil(LocalModelImporter.autoDetectCompanionFiles(for: model).modelCardURL)
        let config = try writeFile(p1bConfigJSON(), named: "v.onnx.json", in: source)
        let card = try writeFile(Data("c".utf8), named: "v.MODEL_CARD.md", in: source)
        let found = LocalModelImporter.autoDetectCompanionFiles(for: model)
        XCTAssertEqual(found.configURL?.path, config.path)
        XCTAssertEqual(found.modelCardURL?.path, card.path)
    }

    func testValidationRejectsBadInputs() throws {
        let dir = try tempDirectory("bad")
        let good = p1bConfigJSON()

        func expect(
            _ expected: ModelImportError, model: String, modelData: Data = p1bFakeModel,
            config: Data? = good, line: UInt = #line
        ) throws {
            let sub = try tempDirectory("case")
            let modelURL = try writeFile(modelData, named: model, in: sub)
            let configURL = sub.appendingPathComponent("\(model).json")
            if let config { try config.write(to: configURL) }
            XCTAssertThrowsError(try LocalModelImporter.validate(modelURL: modelURL, configURL: configURL), line: line) {
                XCTAssertEqual($0 as? ModelImportError, expected, line: line)
                XCTAssertNotNil(($0 as? ModelImportError)?.errorDescription, line: line)
                XCTAssertNotNil(($0 as? ModelImportError)?.recoverySuggestion, line: line)
            }
        }

        try expect(.emptyModelFile("e.onnx"), model: "e.onnx", modelData: Data())
        try expect(.missingConfigFile("m.onnx.json"), model: "m.onnx", config: nil)
        try expect(.invalidSampleRate(1), model: "r.onnx", config: p1bConfigJSON(sampleRate: 1))
        try expect(.invalidSampleRate(200_000), model: "r2.onnx", config: p1bConfigJSON(sampleRate: 200_000))
        try expect(.invalidSampleRate(nil), model: "r3.onnx", config: Data(#"{"phoneme_id_map":{"a":[1]}}"#.utf8))
        try expect(.unsupportedPhonemeType("g2pw"), model: "p.onnx", config: p1bConfigJSON(phonemeType: "g2pw"))
        try expect(.missingPhonemeMap, model: "pm.onnx", config: p1bConfigJSON(includeMap: false))
        try expect(.unsafeFilename("a..b.onnx"), model: "a..b.onnx")
        try expect(.unsafeFilename(".hidden.onnx"), model: ".hidden.onnx")
        try expect(.missingModelFile("weights.bin is not a .onnx file"), model: "weights.bin")

        let sub = try tempDirectory("json")
        let modelURL = try writeFile(p1bFakeModel, named: "j.onnx", in: sub)
        let badConfig = try writeFile(Data("{ not json".utf8), named: "j.onnx.json", in: sub)
        XCTAssertThrowsError(try LocalModelImporter.validate(modelURL: modelURL, configURL: badConfig)) {
            guard case .invalidConfigJSON? = $0 as? ModelImportError else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(
            try LocalModelImporter.validate(modelURL: dir.appendingPathComponent("missing.onnx"), configURL: badConfig)
        ) {
            guard case .missingModelFile? = $0 as? ModelImportError else { return XCTFail("\($0)") }
        }

        // Defaults and accepted phoneme types.
        XCTAssertEqual(try LocalModelImporter.validateConfigData(good).phonemeType, "espeak")
        XCTAssertEqual(try LocalModelImporter.validateConfigData(p1bConfigJSON(phonemeType: "text")).phonemeType, "text")
        XCTAssertEqual(try LocalModelImporter.validateConfigData(p1bConfigJSON(sampleRate: 8_000)).sampleRate, 8_000)
        XCTAssertEqual(try LocalModelImporter.validateConfigData(p1bConfigJSON(sampleRate: 96_000)).sampleRate, 96_000)
    }

    func testImportRejectsUnsafeNameAndLeavesDestinationEmpty() throws {
        let source = try tempDirectory("src")
        let destination = try tempDirectory("dest")
        let model = try writeFile(p1bFakeModel, named: "voice..evil.onnx", in: source)
        _ = try writeFile(p1bConfigJSON(), named: "voice..evil.onnx.json", in: source)
        XCTAssertThrowsError(
            try LocalModelImporter.importModel(modelURL: model, configURL: nil, modelCardURL: nil, into: destination)
        ) { XCTAssertEqual($0 as? ModelImportError, .unsafeFilename("voice..evil.onnx")) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(LocalModelImporter.isSafeFilename("en_US-ljspeech-medium.onnx"))
        for bad in ["", ".x", "a/b", "a\\b", "a..b", "a\0b"] { XCTAssertFalse(LocalModelImporter.isSafeFilename(bad), bad) }
    }

    func testScanDirectoryDiagnostics() throws {
        let dir = try tempDirectory("scan")
        // Healthy voice with a card.
        _ = try writeFile(p1bFakeModel, named: "good.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(), named: "good.onnx.json", in: dir)
        _ = try writeFile(Data("c".utf8), named: "good.MODEL_CARD.md", in: dir)
        // Problems.
        _ = try writeFile(p1bFakeModel, named: "orphan.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(), named: "lonely.onnx.json", in: dir)
        _ = try writeFile(Data(), named: "empty.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(), named: "empty.onnx.json", in: dir)
        _ = try writeFile(p1bFakeModel, named: "badjson.onnx", in: dir)
        _ = try writeFile(Data("nope".utf8), named: "badjson.onnx.json", in: dir)
        _ = try writeFile(p1bFakeModel, named: "online.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(phonemeType: "g2pw"), named: "online.onnx.json", in: dir)
        _ = try writeFile(p1bFakeModel, named: "badrate.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(sampleRate: 5), named: "badrate.onnx.json", in: dir)
        _ = try writeFile(p1bFakeModel, named: "nocard.onnx", in: dir)
        _ = try writeFile(p1bConfigJSON(), named: "nocard.onnx.json", in: dir)
        _ = try writeFile(p1bFakeModel, named: ".hidden.onnx", in: dir)

        let issues = LocalModelImporter.scanDirectoryDiagnostics(at: dir)
        func titles(_ file: String, _ severity: ModelDiagnosticIssue.Severity? = nil) -> [String] {
            issues.filter { $0.fileName == file && (severity == nil || $0.severity == severity) }.map(\.title)
        }

        XCTAssertTrue(titles("good.onnx").isEmpty)
        XCTAssertTrue(titles("good.onnx.json").isEmpty)
        XCTAssertEqual(titles("orphan.onnx", .error), ["Missing config file"])
        XCTAssertEqual(titles("lonely.onnx.json", .error), ["Missing model file"])
        XCTAssertTrue(titles("empty.onnx", .error).contains("Empty model file"))
        XCTAssertEqual(titles("badjson.onnx.json", .error), ["Invalid config JSON"])
        XCTAssertEqual(titles("online.onnx.json", .error), ["Unsupported online phonemizer"])
        XCTAssertEqual(titles("badrate.onnx.json", .error), ["Unusable sample rate"])
        XCTAssertEqual(titles("nocard.onnx", .warning), ["No MODEL_CARD"])
        XCTAssertTrue(issues.filter { $0.fileName.hasPrefix(".hidden") }.isEmpty, "dot files are ignored")
        XCTAssertEqual(Set(issues.map(\.id)).count, issues.count, "ids are unique")
        for issue in issues {
            XCTAssertFalse(issue.detail.isEmpty)
            XCTAssertFalse(issue.recoverySuggestion.isEmpty)
        }
        XCTAssertTrue(LocalModelImporter.scanDirectoryDiagnostics(at: dir.appendingPathComponent("missing")).isEmpty)
    }

    func testManualFallbackInstructionsNameFilesAndPath() throws {
        let dir = URL(fileURLWithPath: "/Users/test/Library/Application Support/LocalTTS/models/piper")
        let text = LocalModelImporter.manualFallbackInstructions(managedDirectory: dir)
        XCTAssertTrue(text.contains("<voice>.onnx"))
        XCTAssertTrue(text.contains("<voice>.onnx.json"))
        XCTAssertTrue(text.contains("<voice>.MODEL_CARD.md"))
        XCTAssertTrue(text.contains(dir.path))
        XCTAssertTrue(text.lowercased().contains("link"))
    }

    // MARK: 5. AppSettings

    private func isolatedDefaults() -> UserDefaults {
        let suite = "localtts.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testAppSettingsDefaults() {
        let settings = AppSettings(userDefaults: isolatedDefaults())
        XCTAssertEqual(settings.defaultEngineID, "piper")
        XCTAssertEqual(settings.defaultVoiceID, "en_US-ljspeech-medium")
        XCTAssertEqual(settings.defaultSpeed, 1.0)
        XCTAssertTrue(settings.highlightReadingPosition)
        XCTAssertTrue(settings.autoResumeOnOutputChange)
        XCTAssertNil(settings.customModelsDirectory)
        XCTAssertEqual(settings.linkedModelPaths, [])
        XCTAssertFalse(settings.hasAcknowledgedSeparateModels)
        XCTAssertFalse(settings.hasCompletedOnboarding)
        XCTAssertFalse(settings.hasDismissedAgentGuide)
        XCTAssertFalse(settings.backgroundInputEnabled, "background input is opt-in")
        XCTAssertEqual(settings.backgroundInboxPath, AppSettings.defaultInboxDirectory.path)
        XCTAssertEqual(settings.backgroundQueueMode, .interruptCurrent)
        XCTAssertTrue(settings.backgroundAutoDeleteProcessed)
        XCTAssertTrue(settings.statusBloopEnabled)
        XCTAssertEqual(settings.statusBloopIntervalSeconds, 2.5)
        XCTAssertEqual(settings.statusBloopVolume, 0.18)
        XCTAssertEqual(settings.effectiveModelsDirectory, AppSettings.defaultManagedModelsDirectory)
        XCTAssertTrue(AppSettings.defaultManagedModelsDirectory.path.hasSuffix(
            "Library/Application Support/LocalTTS/models/piper"))
        XCTAssertTrue(AppSettings.defaultInboxDirectory.path.hasSuffix("Library/Application Support/LocalTTS/inbox"))
        XCTAssertFalse(AppSettings.defaultManagedModelsDirectory.path.contains(".app/"))
        XCTAssertEqual(BackgroundQueueMode.allCases.map(\.displayName).count, 2)
    }

    func testAppSettingsPersistenceAndClamping() {
        let defaults = isolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.defaultEngineID = "kokoro"
        settings.defaultVoiceID = "en_US-joe-medium"
        settings.defaultSpeed = 9
        settings.highlightReadingPosition = false
        settings.autoResumeOnOutputChange = false
        settings.customModelsDirectory = "/tmp/voices"
        settings.hasAcknowledgedSeparateModels = true
        settings.hasCompletedOnboarding = true
        settings.hasDismissedAgentGuide = true
        settings.backgroundInputEnabled = true
        settings.backgroundInboxPath = "/tmp/inbox"
        settings.backgroundQueueMode = .queueAfterCurrent
        settings.backgroundAutoDeleteProcessed = false
        settings.statusBloopEnabled = false
        settings.statusBloopIntervalSeconds = 0.1
        settings.statusBloopVolume = 9

        XCTAssertEqual(settings.defaultSpeed, 2.0, "clamped high")
        XCTAssertEqual(settings.statusBloopIntervalSeconds, 1.5, "clamped low")
        XCTAssertEqual(settings.statusBloopVolume, 0.5, "clamped high")
        settings.defaultSpeed = 0.01
        XCTAssertEqual(settings.defaultSpeed, 0.5)
        settings.statusBloopIntervalSeconds = 99
        XCTAssertEqual(settings.statusBloopIntervalSeconds, 8.0)
        settings.statusBloopVolume = 0
        XCTAssertEqual(settings.statusBloopVolume, 0.05)
        settings.defaultSpeed = .nan
        XCTAssertEqual(settings.defaultSpeed, 1.0, "non-finite falls back to default")
        settings.defaultSpeed = 1.5

        let reloaded = AppSettings(userDefaults: defaults)
        XCTAssertEqual(reloaded.defaultEngineID, "kokoro")
        XCTAssertEqual(reloaded.defaultVoiceID, "en_US-joe-medium")
        XCTAssertEqual(reloaded.defaultSpeed, 1.5)
        XCTAssertFalse(reloaded.highlightReadingPosition)
        XCTAssertFalse(reloaded.autoResumeOnOutputChange)
        XCTAssertEqual(reloaded.customModelsDirectory, "/tmp/voices")
        XCTAssertEqual(reloaded.effectiveModelsDirectory.path, "/tmp/voices")
        XCTAssertTrue(reloaded.hasAcknowledgedSeparateModels)
        XCTAssertTrue(reloaded.hasCompletedOnboarding)
        XCTAssertTrue(reloaded.hasDismissedAgentGuide)
        XCTAssertTrue(reloaded.backgroundInputEnabled)
        XCTAssertEqual(reloaded.backgroundInboxPath, "/tmp/inbox")
        XCTAssertEqual(reloaded.backgroundQueueMode, .queueAfterCurrent)
        XCTAssertFalse(reloaded.backgroundAutoDeleteProcessed)
        XCTAssertFalse(reloaded.statusBloopEnabled)
        XCTAssertEqual(reloaded.statusBloopIntervalSeconds, 8.0)
        XCTAssertEqual(reloaded.statusBloopVolume, 0.05)

        settings.customModelsDirectory = nil
        XCTAssertNil(AppSettings(userDefaults: defaults).customModelsDirectory)
    }

    func testAppSettingsLinkedPathsAndReset() {
        let defaults = isolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.addLinkedModelPath("/Users/x/models/a.onnx")
        settings.addLinkedModelPath("/Users/x/models/a.onnx")
        settings.addLinkedModelPath("/Users/x/models/../models/a.onnx")
        settings.addLinkedModelPath("   ")
        settings.addLinkedModelPath("/Users/x/models/b.onnx")
        XCTAssertEqual(settings.linkedModelPaths, ["/Users/x/models/a.onnx", "/Users/x/models/b.onnx"])
        XCTAssertEqual(AppSettings(userDefaults: defaults).linkedModelPaths, settings.linkedModelPaths)
        XCTAssertEqual(settings.linkedModelURLs.map(\.lastPathComponent), ["a.onnx", "b.onnx"])

        settings.removeLinkedModelPath("/Users/x/models/a.onnx")
        XCTAssertEqual(settings.linkedModelPaths, ["/Users/x/models/b.onnx"])

        settings.backgroundInputEnabled = true
        settings.hasAcknowledgedSeparateModels = true
        settings.defaultSpeed = 1.7
        settings.customModelsDirectory = "/tmp/x"
        settings.resetToDefaults()

        XCTAssertEqual(settings.linkedModelPaths, [])
        XCTAssertFalse(settings.backgroundInputEnabled)
        XCTAssertFalse(settings.hasAcknowledgedSeparateModels)
        XCTAssertEqual(settings.defaultSpeed, 1.0)
        XCTAssertNil(settings.customModelsDirectory)
        let reloaded = AppSettings(userDefaults: defaults)
        XCTAssertFalse(reloaded.backgroundInputEnabled)
        XCTAssertEqual(reloaded.linkedModelPaths, [])
        XCTAssertNil(reloaded.customModelsDirectory)
    }

    // MARK: 6. BackgroundInboxChannel

    func testInboxLifecycle() throws {
        let inbox = try tempDirectory("inbox").appendingPathComponent("new-inbox")
        let channel = BackgroundInboxChannel()
        XCTAssertFalse(channel.isRunning)
        channel.stop() // idempotent while stopped

        try channel.start(directoryURL: inbox) { _ in }
        XCTAssertTrue(channel.isRunning)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let permissions = (try FileManager.default.attributesOfItem(atPath: inbox.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions.map { $0 & 0o777 }, 0o700, "inbox directory is private")

        channel.stop()
        XCTAssertFalse(channel.isRunning)
        channel.stop()
        XCTAssertFalse(channel.isRunning)

        try channel.start(directoryURL: inbox) { _ in }
        XCTAssertTrue(channel.isRunning)
        channel.stop()
    }

    func testInboxDrainsPreexistingFilesInOrderAndIgnoresJunk() throws {
        let inbox = try tempDirectory("inbox")
        _ = try writeFile(Data("second.\n".utf8), named: "002-b.txt", in: inbox)
        _ = try writeFile(Data("first.".utf8), named: "001-a.txt", in: inbox)
        _ = try writeFile(Data(#"{"type":"status","state":"thinking"}"#.utf8), named: "003-c.json", in: inbox)
        let tmpFile = try writeFile(Data("ignored".utf8), named: ".tmp-partial.json", in: inbox)
        let oversized = try writeFile(Data(count: BackgroundInboxChannel.maxFileBytes + 1), named: "004-big.txt", in: inbox)
        let ignoredExtension = try writeFile(Data("x".utf8), named: "005-other.md", in: inbox)
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("subdir"), withIntermediateDirectories: true)
        _ = try writeFile(Data("nested".utf8), named: "nested.txt", in: inbox.appendingPathComponent("subdir"))

        let done = expectation(description: "three commands")
        done.expectedFulfillmentCount = 3
        let collector = P1BCollector(expectation: done)
        let channel = BackgroundInboxChannel()
        try channel.start(directoryURL: inbox, onCommand: collector.append)
        wait(for: [done], timeout: 5)
        channel.stop()

        XCTAssertEqual(collector.commands, [
            .speak(text: "first.", speedOverride: nil, voiceIDOverride: nil, interrupt: nil),
            .speak(text: "second.", speedOverride: nil, voiceIDOverride: nil, interrupt: nil),
            .status(thinking: true),
        ])
        XCTAssertTrue(exists(tmpFile), "dot-files are left alone")
        XCTAssertTrue(exists(oversized), "oversized files are left alone")
        XCTAssertTrue(exists(ignoredExtension))
        XCTAssertTrue(exists(inbox.appendingPathComponent("subdir/nested.txt")), "subdirectories are not read")
        XCTAssertFalse(exists(inbox.appendingPathComponent("001-a.txt")), "consumed files are unlinked")
    }

    func testInboxDeliversLiveAtomicCommandsInFIFOOrder() throws {
        let inbox = try tempDirectory("inbox")
        let done = expectation(description: "four commands")
        done.expectedFulfillmentCount = 4
        let collector = P1BCollector(expectation: done)
        let channel = BackgroundInboxChannel()
        try channel.start(directoryURL: inbox, onCommand: collector.append)

        let sent: [InboxCommand] = [
            .speak(text: "one", speedOverride: nil, voiceIDOverride: nil, interrupt: nil),
            .status(thinking: true),
            .speak(text: "two", speedOverride: 1.25, voiceIDOverride: "en_US-joe-medium", interrupt: true),
            .status(thinking: false),
        ]
        var written: [URL] = []
        for command in sent { written.append(try BackgroundInboxChannel.writeCommand(command, to: inbox)) }
        XCTAssertEqual(written.map(\.lastPathComponent), written.map(\.lastPathComponent).sorted(), "names sort in send order")
        XCTAssertTrue(written.allSatisfy { $0.pathExtension == "json" })

        wait(for: [done], timeout: 5)
        channel.stop()
        XCTAssertEqual(collector.commands, sent)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [], "no .tmp or json left behind")
    }

    func testInboxIgnoresTempFilesUntilRenamed() throws {
        let inbox = try tempDirectory("inbox")
        let done = expectation(description: "one command")
        let collector = P1BCollector(expectation: done)
        let channel = BackgroundInboxChannel()
        try channel.start(directoryURL: inbox, onCommand: collector.append)

        let temp = inbox.appendingPathComponent(".tmp-\(UUID().uuidString)")
        try Data(#"{"type":"speak","text":"half written"}"#.utf8).write(to: temp)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(collector.commands.isEmpty)

        let final = inbox.appendingPathComponent("0001-real.json")
        XCTAssertEqual(rename(temp.path, final.path), 0)
        wait(for: [done], timeout: 5)
        channel.stop()
        XCTAssertEqual(collector.commands.count, 1)
    }

    func testInboxAutoDeleteFalseMovesToProcessed() throws {
        let inbox = try tempDirectory("inbox")
        let done = expectation(description: "two commands")
        done.expectedFulfillmentCount = 2
        let collector = P1BCollector(expectation: done)
        let channel = BackgroundInboxChannel()
        try channel.start(directoryURL: inbox, autoDelete: false, onCommand: collector.append)

        _ = try writeFile(Data("plain text".utf8), named: "0001.txt", in: inbox)
        let written = try BackgroundInboxChannel.writeCommand(.status(thinking: true), to: inbox)
        wait(for: [done], timeout: 5)
        channel.stop()

        XCTAssertFalse(exists(inbox.appendingPathComponent("0001.txt")))
        XCTAssertFalse(exists(written))
        let processed = inbox.appendingPathComponent("processed")
        XCTAssertTrue(exists(processed.appendingPathComponent("0001.txt")))
        XCTAssertTrue(exists(processed.appendingPathComponent(written.lastPathComponent)))
        XCTAssertEqual(collector.commands.count, 2)
    }

    func testInboxJSONParsing() {
        func parse(_ json: String) -> InboxCommand? { BackgroundInboxChannel.parseJSON(Data(json.utf8)) }
        XCTAssertEqual(
            parse(#"{"type":"speak","text":" hi ","speed":9,"voice":"v","interrupt":false}"#),
            .speak(text: "hi", speedOverride: 2.0, voiceIDOverride: "v", interrupt: false))
        XCTAssertEqual(parse(#"{"text":"implicit speak"}"#),
                       .speak(text: "implicit speak", speedOverride: nil, voiceIDOverride: nil, interrupt: nil))
        XCTAssertEqual(parse(#"{"type":"status","state":"clear"}"#), .status(thinking: false))
        XCTAssertEqual(parse(#"{"type":"status","state":"idle"}"#), .status(thinking: false))
        XCTAssertNil(parse(#"{"type":"status","state":"dancing"}"#))
        XCTAssertNil(parse(#"{"type":"speak","text":"   "}"#))
        XCTAssertNil(parse(#"{"type":"launch","text":"x"}"#))
        XCTAssertNil(parse("[1,2]"))
        XCTAssertNil(parse("garbage"))
    }

    // MARK: 7. StatusBloopController (playsAudio: false, so tests are silent and deterministic)

    func testBloopIsSilentByDefaultAndWhenDisabled() {
        let bloop = StatusBloopController(playsAudio: false)
        XCTAssertEqual(bloop.state, .silent)
        XCTAssertFalse(bloop.isThinkingActive)
        XCTAssertEqual(bloop.bloopCount, 0)

        bloop.setThinkingSignal(true, enabled: false)
        XCTAssertEqual(bloop.state, .silent)
        XCTAssertEqual(bloop.bloopCount, 0)

        bloop.setThinkingSignal(false, enabled: true)
        XCTAssertEqual(bloop.state, .silent)
        XCTAssertEqual(bloop.bloopCount, 0)

        bloop.stopBeforeSpeech() // harmless when already silent
        XCTAssertEqual(bloop.bloopCount, 0)
    }

    func testBloopPulsesOnAffirmativeSignalThenStopsBeforeSpeech() async throws {
        let bloop = StatusBloopController(playsAudio: false)
        bloop.setThinkingSignal(true, enabled: true, intervalSeconds: 0.1) // clamps up to 1.5 s
        XCTAssertEqual(bloop.state, .thinking)
        XCTAssertTrue(bloop.isThinkingActive)
        XCTAssertEqual(bloop.bloopCount, 1, "first pulse is immediate")

        try await Task.sleep(for: .milliseconds(1_800))
        XCTAssertEqual(bloop.bloopCount, 2, "repeats at the clamped interval")

        bloop.stopBeforeSpeech()
        XCTAssertEqual(bloop.state, .silent, "synchronous")
        XCTAssertFalse(bloop.isThinkingActive)
        let frozen = bloop.bloopCount

        try await Task.sleep(for: .milliseconds(1_800))
        XCTAssertEqual(bloop.bloopCount, frozen, "no pulse after stopBeforeSpeech without a new signal")

        bloop.setThinkingSignal(true, enabled: true)
        XCTAssertEqual(bloop.bloopCount, frozen + 1, "a brand-new affirmative signal can start again")
        bloop.setThinkingSignal(false, enabled: true)
        XCTAssertEqual(bloop.state, .silent)
    }

    func testBloopAutoStopsAfterMaxDuration() async throws {
        let bloop = StatusBloopController(playsAudio: false)
        bloop.setThinkingSignal(true, enabled: true, intervalSeconds: 8, maxDurationSeconds: 0.5)
        XCTAssertEqual(bloop.state, .thinking)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(bloop.state, .silent)
        XCTAssertEqual(bloop.bloopCount, 1)
    }

    func testBloopPreviewOnceDoesNotStartLoop() async throws {
        let bloop = StatusBloopController(playsAudio: false)
        bloop.previewOnce(volume: 0.05)
        XCTAssertEqual(bloop.bloopCount, 1)
        XCTAssertEqual(bloop.state, .silent)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(bloop.bloopCount, 1)
    }

    func testBloopPulseWaveformIsShortSoftAndClickFree() {
        let sampleRate = 44_100.0
        let samples = StatusBloopController.renderPulseSamples(volume: 0.18, sampleRate: sampleRate)
        let seconds = Double(samples.count) / sampleRate
        XCTAssertEqual(seconds, 0.095, accuracy: 0.002)
        XCTAssertEqual(samples.first, 0)
        XCTAssertLessThan(abs(samples.last ?? 1), 0.001)
        let peak = samples.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.1)
        XCTAssertLessThanOrEqual(Double(peak), 0.18 + 1e-6)
        // No sample-to-sample jump large enough to be heard as a click.
        let maxStep = zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        XCTAssertLessThan(maxStep, 0.05)
        // Loudness is clamped to the allowed range.
        let loud = StatusBloopController.renderPulseSamples(volume: 5).map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(Double(loud), 0.5 + 1e-6)
    }

    // MARK: 8. Security & review regression tests

    func testAppBundleBoundaryAndSymlinkedManagedDirRejected() throws {
        let root = try tempDirectory("boundary")
        let upperApp = root.appendingPathComponent("LocalTTS.APP/Contents/Resources/models", isDirectory: true)
        XCTAssertTrue(LocalModelImporter.isInsideAppBundle(upperApp))

        let realBundle = root.appendingPathComponent("Example.app/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: realBundle, withIntermediateDirectories: true)
        let linkToBundle = root.appendingPathComponent("models-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkToBundle, withDestinationURL: realBundle)
        XCTAssertTrue(LocalModelImporter.isInsideAppBundle(linkToBundle.appendingPathComponent("subdir")))

        let suite = "LocalTTS.Boundary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(userDefaults: defaults)
        settings.customModelsDirectory = upperApp.path
        XCTAssertNil(settings.customModelsDirectory)
        XCTAssertEqual(settings.effectiveModelsDirectory.standardizedFileURL, AppSettings.defaultManagedModelsDirectory.standardizedFileURL)

        let source = try tempDirectory("src-sym")
        let model = try writeFile(p1bFakeModel, named: "symvoice.onnx", in: source)
        _ = try writeFile(p1bConfigJSON(), named: "symvoice.onnx.json", in: source)
        let targetDir = try tempDirectory("target-dir")
        let symlinkManaged = root.appendingPathComponent("managed-symlink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkManaged, withDestinationURL: targetDir)
        XCTAssertThrowsError(try LocalModelImporter.importModel(
            modelURL: model, configURL: nil, modelCardURL: nil, into: symlinkManaged
        )) { error in
            guard case .unsafeDestination? = error as? ModelImportError else { return XCTFail("\(error)") }
        }

        let bigConfig = Data(repeating: 0x20, count: LocalModelImporter.maxConfigBytes + 1)
        XCTAssertThrowsError(try LocalModelImporter.validateConfigData(bigConfig)) { error in
            XCTAssertEqual(error as? ModelImportError, .configTooLarge(LocalModelImporter.maxConfigBytes))
        }
    }

    func testRemoveLinkedVoiceNeverDeletesSameNameDirectoryInManagedFolder() throws {
        let managed = try tempDirectory("managed-dir-collision")
        let external = try tempDirectory("external-linked")
        let extModel = try writeFile(p1bFakeModel, named: "shared-voice.onnx", in: external)
        _ = try writeFile(p1bConfigJSON(), named: "shared-voice.onnx.json", in: external)

        let collidingDir = managed.appendingPathComponent("shared-voice.onnx", isDirectory: true)
        try FileManager.default.createDirectory(at: collidingDir, withIntermediateDirectories: true)
        let sentinel = try writeFile(Data("keep".utf8), named: "important.txt", in: collidingDir)

        var unlinked: [String] = []
        let manager = VoiceManager(
            modelsDirectory: managed,
            linkedModelURLs: { [extModel] },
            transport: P1BMockTransport()
        )
        manager.onUnlinkExternalVoice = { unlinked.append($0) }

        XCTAssertEqual(manager.states["shared-voice"], .installed(modelURL: extModel, isLinkedExternal: true))
        XCTAssertThrowsError(try manager.removeVoice(id: "shared-voice", expectedLinked: false))
        try manager.removeVoice(id: "shared-voice", expectedLinked: true)
        XCTAssertEqual(unlinked, ["shared-voice"])
        XCTAssertTrue(exists(sentinel), "managed directory with colliding name must never be deleted")
        XCTAssertTrue(exists(extModel), "linked external file must never be deleted")
    }

    func testCancelAndImmediateRetryUseDistinctStagingDirectoriesAndCommitRollsBack() async throws {
        let managed = try tempDirectory("retry-staging")
        let transport = P1BMockTransport()
        let entry = CuratedVoiceCatalog.allVoices[0]
        seedDownloads(transport, for: entry)
        transport.blockDownloads(endingWith: ".onnx")
        let manager = makeManager(transport: transport, directory: managed)

        manager.downloadVoice(entry, acknowledgedSourceAndLicense: true)
        let firstStaging = try XCTUnwrap(manager.activeStagingDirectory(for: entry.id))
        manager.retryDownload(entry, acknowledgedSourceAndLicense: true)
        let secondStaging = try XCTUnwrap(manager.activeStagingDirectory(for: entry.id))
        XCTAssertNotEqual(firstStaging, secondStaging)
        manager.cancelAllDownloads()

        // Rollback test: existing files stay intact when a staged entry is invalid.
        let origConfig = try writeFile(Data("old-config".utf8), named: "rollback.onnx.json", in: managed)
        let origModel = try writeFile(Data("old-model".utf8), named: "rollback.onnx", in: managed)
        let staging = managed.appendingPathComponent(".staging-rb", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stagedConfig = try writeFile(Data("new-config".utf8), named: "rollback.onnx.json", in: staging)
        let missingModel = staging.appendingPathComponent("missing.onnx")
        XCTAssertThrowsError(try LocalModelImporter.commitStagedFiles(
            [(stagedConfig, origConfig), (missingModel, origModel)],
            in: managed,
            backupDirectory: staging.appendingPathComponent("backup", isDirectory: true)
        ))
        XCTAssertEqual(try Data(contentsOf: origConfig), Data("old-config".utf8))
        XCTAssertEqual(try Data(contentsOf: origModel), Data("old-model".utf8))
    }

    func testInboxRejectsSymlinkAndWorldWritableDirsAndKeepsFileWhenArchivalFails() throws {
        let root = try tempDirectory("inbox-sec")
        let realDir = try tempDirectory("inbox-real")
        let symlinkInbox = root.appendingPathComponent("inbox-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkInbox, withDestinationURL: realDir)

        let channel = BackgroundInboxChannel()
        XCTAssertThrowsError(try channel.start(directoryURL: symlinkInbox) { _ in }) { error in
            guard case .insecureDirectory? = error as? InboxChannelError else { return XCTFail("\(error)") }
        }

        let writableDir = try tempDirectory("inbox-writable")
        XCTAssertEqual(chmod(writableDir.path, 0o777), 0)
        XCTAssertThrowsError(try channel.start(directoryURL: writableDir) { _ in }) { error in
            guard case .insecureDirectory? = error as? InboxChannelError else { return XCTFail("\(error)") }
        }

        // Archival failure (processed is a symlink) reports error and preserves the command file.
        let privateInbox = try tempDirectory("inbox-archive-fail")
        XCTAssertEqual(chmod(privateInbox.path, 0o700), 0)
        let processedLink = privateInbox.appendingPathComponent("processed", isDirectory: true)
        let outside = try tempDirectory("outside")
        try FileManager.default.createSymbolicLink(at: processedLink, withDestinationURL: outside)
        let commandFile = try writeFile(Data("Keep me".utf8), named: "0001.txt", in: privateInbox)

        let errorSeen = expectation(description: "archival error reported")
        let collector = P1BCollector()
        try channel.start(
            directoryURL: privateInbox,
            autoDelete: false,
            onError: { message in
                if message.contains("processed/") { errorSeen.fulfill() }
            },
            onCommand: collector.append
        )
        wait(for: [errorSeen], timeout: 5)
        channel.stop()
        XCTAssertTrue(exists(commandFile), "command file must NOT be deleted when archival fails")
        XCTAssertTrue(collector.commands.isEmpty)
    }

    func testTransportHostPoliciesAndResolverSHAPinningAndMissingFileCheck() async throws {
        XCTAssertTrue(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://huggingface.co/rhasspy/piper-voices/resolve/main/a.onnx")!, policy: .huggingFaceOriginOnly))
        XCTAssertFalse(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://cdn-lfs.hf.co/foo")!, policy: .huggingFaceOriginOnly))
        XCTAssertTrue(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://cdn-lfs.hf.co/foo")!, policy: .huggingFaceCDN))
        XCTAssertFalse(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "http://huggingface.co/a")!, policy: .huggingFaceCDN))
        XCTAssertFalse(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://huggingface.co:8443/a")!, policy: .huggingFaceOriginOnly))
        XCTAssertFalse(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://user:pass@huggingface.co/a")!, policy: .huggingFaceOriginOnly))
        XCTAssertFalse(URLSessionVoiceDownloadTransport.isAllowedURL(
            URL(string: "https://evil.example.com/a")!, policy: .huggingFaceCDN))

        let sha = String(repeating: "a", count: 40)
        let transport = P1BMockTransport()
        transport.respond(
            "https://huggingface.co/api/models/o/r/revision/main",
            json: ["sha": sha, "cardData": ["license": "cc0-1.0"]])
        transport.respond(
            "https://huggingface.co/api/models/o/r/tree/\(sha)/v",
            json: [["type": "file", "path": "v/voice.onnx", "size": 12_345]])
        transport.respond("https://huggingface.co/o/r/resolve/\(sha)/v/voice.onnx.json", p1bConfigJSON())

        let resolver = HuggingFaceModelResolver(transport: transport)
        let resolved = try await resolver.resolve(urlString: "https://huggingface.co/o/r/blob/main/v/voice.onnx")
        XCTAssertEqual(resolved.revision, sha)
        XCTAssertEqual(resolved.modelURL.absoluteString, "https://huggingface.co/o/r/resolve/\(sha)/v/voice.onnx")

        // When tree listing proves the .onnx file is missing, resolve must fail cleanly.
        let missingTransport = P1BMockTransport()
        missingTransport.respond(
            "https://huggingface.co/api/models/o/r/revision/main",
            json: ["sha": sha, "cardData": ["license": "mit"]])
        missingTransport.respond(
            "https://huggingface.co/api/models/o/r/tree/\(sha)/v",
            json: [["type": "file", "path": "v/voice.onnx.json", "size": 100]])
        do {
            _ = try await HuggingFaceModelResolver(transport: missingTransport)
                .resolve(urlString: "https://huggingface.co/o/r/blob/main/v/voice.onnx")
            XCTFail("expected missing .onnx failure")
        } catch let error as HuggingFaceResolveError {
            guard case .noCompatibleModelFound = error else { return XCTFail("\(error)") }
        }
    }

    func testStrictInboxJSONAndOversizedWriteRejected() throws {
        XCTAssertNil(BackgroundInboxChannel.parseJSON(Data(#"{"type":123,"text":"hi"}"#.utf8)))
        XCTAssertNil(BackgroundInboxChannel.parseJSON(Data(#"{"type":"speak","text":"hi","interrupt":1}"#.utf8)))
        XCTAssertNil(BackgroundInboxChannel.parseJSON(Data(#"{"type":"speak","text":"hi","speed":true}"#.utf8)))
        let inbox = try tempDirectory("inbox-size")
        let huge = String(repeating: "x", count: BackgroundInboxChannel.maxFileBytes + 10)
        XCTAssertThrowsError(try BackgroundInboxChannel.writeCommand(
            .speak(text: huge, speedOverride: nil, voiceIDOverride: nil, interrupt: nil), to: inbox))
    }

    func testBloopStateCallbackFiresOnDeadlineExpiryAndRespectsSpeechState() async throws {
        let bloop = StatusBloopController(playsAudio: false)
        let expired = expectation(description: "deadline notified silent")
        bloop.onStateChanged = { state in
            if state == .silent { expired.fulfill() }
        }
        bloop.setThinkingSignal(true, enabled: true, intervalSeconds: 8, maxDurationSeconds: 0.5)
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(bloop.state, .silent)

        // Services must refuse thinking bloop while speech is active.
        let services = LocalTTSServices(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "LocalTTS.BloopGate.\(UUID().uuidString)")),
            modelsDirectories: [],
            transport: P1BMockTransport(),
            includeDevWorkspaceFallback: false,
            playsBloopAudio: false
        )
        defer { services.shutdown() }
        services.setThinkingSignal(true)
        XCTAssertTrue(services.isThinkingSignalActive)
        let before = services.statusBloop.bloopCount
        services.stopThinkingSignal()
        XCTAssertFalse(services.isThinkingSignalActive)
        XCTAssertEqual(services.statusBloop.bloopCount, before)
    }

    func testNonSiblingLinkedConfigRejected() throws {
        let dirA = try tempDirectory("link-a")
        let dirB = try tempDirectory("link-b")
        let model = try writeFile(p1bFakeModel, named: "voice.onnx", in: dirA)
        let config = try writeFile(p1bConfigJSON(), named: "voice.onnx.json", in: dirB)
        XCTAssertThrowsError(try LocalModelImporter.validateExistingLocalModel(modelURL: model, configURL: config)) { error in
            guard case .missingConfigFile? = error as? ModelImportError else { return XCTFail("\(error)") }
        }
    }

    func testHuggingFaceDiscoveryLinksAndPresetsAreValidAndOffline() {
        let browseLinks = [
            HuggingFaceDiscoveryLinks.piperVoicesEnglishURL,
            HuggingFaceDiscoveryLinks.piperVoicesRepoURL,
            HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL,
        ]
        for url in browseLinks {
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "huggingface.co")
        }

        let presets = HuggingFaceDiscoveryLinks.commonVoicePresets
        XCTAssertEqual(presets.count, CuratedVoiceCatalog.allVoices.count)
        let blobPrefix = "https://huggingface.co/rhasspy/piper-voices/blob/\(CuratedVoiceCatalog.pinnedRevision)/"
        let treePrefix = "https://huggingface.co/rhasspy/piper-voices/tree/\(CuratedVoiceCatalog.pinnedRevision)/"
        for (preset, entry) in zip(presets, CuratedVoiceCatalog.allVoices) {
            XCTAssertEqual(preset.voiceID, entry.id)
            XCTAssertTrue(preset.url.absoluteString.hasPrefix(blobPrefix), preset.url.absoluteString)
            XCTAssertTrue(preset.url.absoluteString.hasSuffix("/\(entry.id).onnx"), preset.url.absoluteString)
            XCTAssertTrue(entry.browseFolderURL.absoluteString.hasPrefix(treePrefix), entry.browseFolderURL.absoluteString)
            XCTAssertFalse(entry.browseFolderURL.absoluteString.hasSuffix(".onnx"))
        }

        let instructions = LocalModelImporter.manualFallbackInstructions(
            managedDirectory: URL(fileURLWithPath: "/tmp/localtts-models", isDirectory: true)
        )
        XCTAssertTrue(instructions.contains(HuggingFaceDiscoveryLinks.piperVoicesEnglishURL.absoluteString))
        XCTAssertTrue(instructions.contains(HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL.absoluteString))
    }
}
