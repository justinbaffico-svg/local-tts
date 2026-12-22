import AppKit
import Combine
import LocalTTSCore
import LocalTTSUI
import XCTest

// MARK: - Test doubles (no test in this file ever touches the real network)

/// In-memory transport that records every request. Unknown URLs answer 404; nothing leaves the process.
final class OfflineUITransport: VoiceDownloadTransport, @unchecked Sendable {
    struct SimulatedFailure: Error, LocalizedError {
        var errorDescription: String? { "Simulated network failure" }
    }

    private let lock = NSLock()
    private var responses: [String: Data] = [:]
    private var failOnce: Set<String> = []
    private var blockedSuffix: String?
    private var downloaded: [URL] = []
    private var fetched: [URL] = []

    func respond(_ url: String, _ data: Data) { lock.withLock { responses[url] = data } }
    func respond(_ url: String, json: Any) {
        // swiftlint:disable:next force_try
        respond(url, try! JSONSerialization.data(withJSONObject: json))
    }
    func respond(_ url: String, text: String) { respond(url, Data(text.utf8)) }
    func failOnce(_ url: String) { lock.withLock { _ = failOnce.insert(url) } }
    func blockDownloads(endingWith suffix: String?) { lock.withLock { blockedSuffix = suffix } }

    var downloadedURLs: [URL] { lock.withLock { downloaded } }
    var fetchedURLs: [URL] { lock.withLock { fetched } }

    func fetchData(from url: URL) async throws -> Data {
        lock.withLock { fetched.append(url) }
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
        lock.withLock { downloaded.append(url) }
        let blocked = lock.withLock { blockedSuffix.map { url.absoluteString.hasSuffix($0) } ?? false }
        if blocked {
            try Data(repeating: 1, count: 512).write(to: destination)
            onProgress(512, 4_096)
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

private func uiConfigJSON() -> Data {
    let object: [String: Any] = [
        "audio": ["sample_rate": 22_050],
        "num_symbols": 256,
        "num_speakers": 1,
        "espeak": ["voice": "en-us"],
        "phoneme_id_map": ["a": [1], "b": [2]],
    ]
    return try! JSONSerialization.data(withJSONObject: object) // swiftlint:disable:this force_try
}

private let uiFakeModel = Data(repeating: 0x4F, count: 4_096)

@MainActor
final class AccessibilityAndCatalogUITests: XCTestCase {
    // MARK: Helpers

    private func tempDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalTTS-2B-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "LocalTTS.UITests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    /// Isolated services: own preferences suite, explicit models folder, mock transport, silent bloop.
    private func makeServices(
        models: URL? = nil,
        live: Bool = false,
        transport: OfflineUITransport = OfflineUITransport(),
        defaults: UserDefaults? = nil
    ) throws -> LocalTTSServices {
        _ = NSApplication.shared
        let prefs = try defaults ?? makeDefaults().0
        var executable: URL?
        var directories: [URL]
        if live {
            let piper = repoRoot.appendingPathComponent(".venv/bin/piper-tts")
            let repoModels = repoRoot.appendingPathComponent("models/piper")
            guard FileManager.default.fileExists(atPath: piper.path),
                  FileManager.default.fileExists(atPath: repoModels.appendingPathComponent("en_US-ljspeech-medium.onnx").path)
            else { throw XCTSkip("The local Piper executable or the en_US-ljspeech-medium model is missing.") }
            executable = piper
            directories = [repoModels]
        } else {
            directories = [try models ?? tempDirectory("models")]
        }
        let services = LocalTTSServices(
            userDefaults: prefs,
            piperExecutableURL: executable,
            modelsDirectories: directories,
            transport: transport,
            includeDevWorkspaceFallback: false,
            playsBloopAudio: false
        )
        addTeardownBlock { @MainActor in services.shutdown() }
        return services
    }

    private func makeController(_ services: LocalTTSServices) -> MainWindowController {
        let controller = MainWindowController(services: services)
        addTeardownBlock { @MainActor in
            controller.coordinator.stop()
            for window in [controller.window, controller.onboardingWindowController.window,
                           controller.voicesWindowController.window, controller.settingsWindowController.window] {
                window?.orderOut(nil)
                window?.close()
            }
        }
        return controller
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func send(_ control: NSControl) {
        guard let action = control.action else { return XCTFail("control has no action") }
        NSApp.sendAction(action, to: control.target, from: control)
    }

    private func writeFixture(named id: String, in directory: URL, card: Bool = false) throws -> URL {
        let model = directory.appendingPathComponent("\(id).onnx")
        try uiFakeModel.write(to: model)
        try uiConfigJSON().write(to: directory.appendingPathComponent("\(id).onnx.json"))
        if card { try Data("* License: CC0".utf8).write(to: directory.appendingPathComponent("\(id).MODEL_CARD.md")) }
        return model
    }

    private func seedCatalogDownload(_ transport: OfflineUITransport, _ entry: CatalogVoiceEntry) {
        transport.respond(entry.modelURL.absoluteString, uiFakeModel)
        transport.respond(entry.configURL.absoluteString, uiConfigJSON())
        transport.respond(entry.modelCardURL.absoluteString, text: "* License: Public domain")
    }

    private func assertNoWeightsFetched(_ transport: OfflineUITransport, file: StaticString = #filePath, line: UInt = #line) {
        for url in transport.fetchedURLs {
            XCTAssertFalse(url.path.lowercased().hasSuffix(".onnx"), "fetched weights: \(url)", file: file, line: line)
            XCTAssertEqual(url.host, "huggingface.co", file: file, line: line)
        }
    }

    private func entry(_ id: String) throws -> CatalogVoiceEntry {
        try XCTUnwrap(CuratedVoiceCatalog.allVoices.first { $0.id == id })
    }

    // MARK: 1. No-model first start & onboarding

    func testNoModelFirstStartShowsBannerAndOnboardingDisclosure() async throws {
        let (defaults, _) = try makeDefaults()
        let services = try makeServices(defaults: defaults)
        let controller = makeController(services)

        XCTAssertTrue(services.coordinator.needsModelSetup)
        XCTAssertTrue(controller.needsModelSetup)
        XCTAssertFalse(controller.noModelBanner.isHidden, "inline setup banner is visible without a model")
        XCTAssertEqual(controller.noModelSetupButton.title, "Set Up Voice…")
        XCTAssertFalse(controller.voicePopup.isEnabled)

        let onboarding = controller.onboardingWindowController
        XCTAssertEqual(onboarding.window?.title, "Set Up a Voice Model")
        XCTAssertEqual(onboarding.window?.frame.size.width ?? 0, 560, accuracy: 40)
        XCTAssertFalse(onboarding.window?.isReleasedWhenClosed ?? true)
        let text = onboarding.disclosureText
        XCTAssertTrue(text.contains(ModelDisclosureCopy.firstStartTitle))
        XCTAssertTrue(text.contains(ModelDisclosureCopy.firstStartBody))
        XCTAssertTrue(text.contains(ModelDisclosureCopy.legalDisclaimerShort))
        XCTAssertTrue(text.contains(ModelDisclosureCopy.acknowledgmentCheckboxTitle))
        XCTAssertTrue(onboarding.disclaimerLabel.stringValue.contains("does not resolve, transfer, or waive"),
                      "acknowledgment must never be presented as waiving developer/distributor obligations")
        XCTAssertFalse(text.lowercased().contains("waives your"), "no wording implies a waiver")
        let path = services.voiceManager.modelsDirectory.path
        XCTAssertEqual(onboarding.storagePathLabel.stringValue, path)
        XCTAssertFalse(path.contains(".app/"), "models never live inside the app bundle")
        XCTAssertTrue(onboarding.storageCalloutLabel.stringValue.contains("outside LocalTTS.app"))

        XCTAssertEqual(onboarding.acknowledgmentCheckbox.state, .off)
        onboarding.acknowledgmentCheckbox.performClick(nil)
        XCTAssertTrue(services.settings.hasAcknowledgedSeparateModels)
        XCTAssertTrue(AppSettings(userDefaults: defaults).hasAcknowledgedSeparateModels, "acknowledgment persists")

        XCTAssertEqual(onboarding.browseButton.accessibilityIdentifier(), "onboardingBrowseButton")
        XCTAssertEqual(onboarding.localButton.accessibilityIdentifier(), "onboardingLocalButton")
        XCTAssertEqual(onboarding.huggingFaceButton.accessibilityIdentifier(), "onboardingHFButton")
        XCTAssertEqual(onboarding.skipButton.accessibilityIdentifier(), "onboardingSkipButton")

        controller.showOnboardingWindow()
        onboarding.huggingFaceButton.performClick(nil)
        XCTAssertEqual(controller.voicesWindowController.selectedTab, .huggingFace)
        XCTAssertFalse(onboarding.window?.isVisible ?? true)
        controller.showOnboardingWindow()
        onboarding.localButton.performClick(nil)
        XCTAssertEqual(controller.voicesWindowController.selectedTab, .localFiles)
        controller.showOnboardingWindow()
        onboarding.browseButton.performClick(nil)
        XCTAssertEqual(controller.voicesWindowController.selectedTab, .catalog)

        controller.showOnboardingWindow()
        XCTAssertTrue(onboarding.window?.isVisible ?? false)
        onboarding.skipButton.performClick(nil)
        XCTAssertFalse(onboarding.window?.isVisible ?? true)
        XCTAssertFalse(controller.noModelBanner.isHidden, "skip keeps the inline banner")
    }

    // MARK: 2. Pause/Resume & live speed

    func testPauseResumeAndLiveSpeedWithoutRestart() async throws {
        let services = try makeServices(live: true)
        let controller = makeController(services)
        let coordinator = controller.coordinator
        XCTAssertTrue(controller.noModelBanner.isHidden)
        XCTAssertEqual(coordinator.selectedVoiceID, "en_US-ljspeech-medium")

        XCTAssertFalse(controller.pauseResumeButton.isEnabled, "nothing to pause yet")
        controller.textView.string = "This sentence is long enough to pause in the middle of playback. "
            + "Here is a second sentence that keeps the audio going for a while. And a third one for good measure."
        controller.playButton.performClick(nil)
        try await waitUntil { coordinator.state == .playing }
        XCTAssertEqual(coordinator.state, .playing)
        XCTAssertEqual(controller.pauseResumeButton.title, "Pause")
        XCTAssertTrue(controller.pauseResumeButton.isEnabled)

        controller.pauseResumeButton.performClick(nil)
        XCTAssertEqual(coordinator.state, .paused)
        XCTAssertEqual(controller.pauseResumeButton.title, "Resume")
        XCTAssertEqual(controller.pauseResumeButton.accessibilityLabel(), "Resume")
        XCTAssertEqual(controller.statusLabel.stringValue.hasPrefix("Paused"), true)
        XCTAssertEqual(controller.lastAnnouncement, "Paused")

        controller.speedSlider.doubleValue = 1.5
        send(controller.speedSlider)
        XCTAssertEqual(coordinator.speed, 1.5, accuracy: 0.001)
        XCTAssertEqual(coordinator.audioController.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(coordinator.state, .paused, "changing speed never stops speech")
        XCTAssertEqual(controller.speedValueLabel.stringValue, "1.50×")

        controller.pauseResumeButton.performClick(nil)
        XCTAssertEqual(coordinator.state, .playing)
        XCTAssertEqual(controller.pauseResumeButton.title, "Pause")
        XCTAssertEqual(controller.lastAnnouncement, "Resumed")
        XCTAssertTrue(controller.countLabel.stringValue.hasPrefix("Segment "), controller.countLabel.stringValue)

        controller.decreaseSpeed()
        XCTAssertEqual(coordinator.speed, 1.4, accuracy: 0.001)
        XCTAssertEqual(coordinator.audioController.playbackRate, 1.4, accuracy: 0.001)
        XCTAssertEqual(coordinator.state, .playing)
        XCTAssertEqual(controller.lastAnnouncement, "Speed 1.4 times")
        controller.resetSpeed()
        XCTAssertEqual(coordinator.speed, 1.0, accuracy: 0.001)

        controller.stopButton.performClick(nil)
        XCTAssertEqual(coordinator.state, .stopped)
        XCTAssertFalse(controller.pauseResumeButton.isEnabled)
        XCTAssertFalse(coordinator.audioController.isEngineRunning)
        XCTAssertTrue(controller.countLabel.stringValue.contains("words ·"))
    }

    // MARK: 3. Reading-position highlight

    func testReadingPositionHighlightAppliesClearsAndRespectsToggle() async throws {
        let services = try makeServices(live: true)
        let controller = makeController(services)
        let coordinator = controller.coordinator
        let layoutManager = try XCTUnwrap(controller.textView.layoutManager)
        controller.textView.string = "First sentence is spoken now. The second sentence follows it. A third sentence ends it."

        controller.playCurrentText()
        try await waitUntil { coordinator.activeHighlightRange != nil && controller.currentHighlightRange != nil }
        let range = try XCTUnwrap(controller.currentHighlightRange)
        XCTAssertEqual(range, coordinator.activeHighlightRange)
        XCTAssertNotNil(layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: range.location, effectiveRange: nil))

        controller.stopPlayback()
        XCTAssertNil(controller.currentHighlightRange)
        XCTAssertNil(layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: range.location, effectiveRange: nil),
                     "highlight is cleared on stop")

        services.settings.highlightReadingPosition = false
        controller.playCurrentText()
        try await waitUntil { coordinator.activeHighlightRange != nil }
        XCTAssertNotNil(coordinator.activeHighlightRange)
        XCTAssertNil(controller.currentHighlightRange, "toggle off means no highlight")
        XCTAssertNil(layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: 0, effectiveRange: nil))
        controller.stopPlayback()
    }

    // MARK: 4. Open text file

    func testLoadTextFileSupportsTxtMarkdownAndRTFAsPlainText() async throws {
        let services = try makeServices()
        let controller = makeController(services)
        let directory = try tempDirectory("text")

        let txt = directory.appendingPathComponent("note.txt")
        try "Hello from a text file.\nSecond line.".write(to: txt, atomically: true, encoding: .utf8)
        try controller.loadTextFile(at: txt)
        XCTAssertEqual(controller.textView.string, "Hello from a text file.\nSecond line.")
        XCTAssertEqual(controller.lastAnnouncement, "Opened note.txt")

        let markdown = directory.appendingPathComponent("readme.md")
        try "# Title\n\nBody text.".write(to: markdown, atomically: true, encoding: .utf8)
        try controller.loadTextFile(at: markdown)
        XCTAssertEqual(controller.textView.string, "# Title\n\nBody text.")

        let attributed = NSAttributedString(string: "Rich RTF text", attributes: [
            .foregroundColor: NSColor.red, .font: NSFont.boldSystemFont(ofSize: 30),
        ])
        let rtfData = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                          documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let rtf = directory.appendingPathComponent("styled.rtf")
        try rtfData.write(to: rtf)
        try controller.loadTextFile(at: rtf)
        XCTAssertEqual(controller.textView.string, "Rich RTF text")
        let color = controller.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertNotEqual(color, .red, "formatting is stripped")
        XCTAssertTrue(controller.playButton.isEnabled || !controller.coordinator.availableEngines.contains { $0.isAvailable })

        let pdf = directory.appendingPathComponent("doc.pdf")
        try Data([0x25, 0x50]).write(to: pdf)
        XCTAssertThrowsError(try controller.loadTextFile(at: pdf))
        XCTAssertEqual(controller.textView.string, "Rich RTF text", "a rejected file leaves the editor untouched")
    }

    // MARK: 5. Actionable error banner

    func testPlayWithoutModelShowsActionableErrorBannerAndRecovery() async throws {
        let services = try makeServices()
        let controller = makeController(services)
        XCTAssertTrue(controller.errorBanner.isHidden)

        controller.textView.string = "Speak this, please."
        controller.playCurrentText()
        XCTAssertFalse(controller.errorBanner.isHidden)
        XCTAssertEqual(controller.errorTitleLabel.stringValue, "No Voice Model Installed")
        XCTAssertFalse(controller.errorMessageLabel.stringValue.isEmpty)
        XCTAssertFalse(controller.errorActionButton.isHidden)
        XCTAssertEqual(controller.errorActionButton.title, "Set Up Voice…")
        XCTAssertEqual(controller.displayedError?.action, .openModelSetup)
        XCTAssertTrue(controller.lastAnnouncement?.hasPrefix("Error:") ?? false)

        controller.errorActionButton.performClick(nil)
        XCTAssertTrue(controller.onboardingWindowController.window?.isVisible ?? false, "recovery opens onboarding")

        controller.errorDismissButton.performClick(nil)
        XCTAssertTrue(controller.errorBanner.isHidden)
        XCTAssertNil(controller.displayedError)

        controller.perform(.openSettings)
        XCTAssertTrue(controller.settingsWindowController.window?.isVisible ?? false)
        controller.perform(.openVoices)
        XCTAssertEqual(controller.voicesWindowController.selectedTab, .catalog)
        XCTAssertTrue(controller.voicesWindowController.window?.isVisible ?? false)
    }

    // MARK: 6. Quick guide banner

    func testQuickGuideBannerDismissPersistsAndToggles() async throws {
        let (defaults, _) = try makeDefaults()
        let services = try makeServices(defaults: defaults)
        let controller = makeController(services)

        XCTAssertFalse(controller.agentGuideBanner.isHidden, "visible on first open")
        controller.dismissGuideButton.performClick(nil)
        XCTAssertTrue(controller.agentGuideBanner.isHidden)
        XCTAssertTrue(services.settings.hasDismissedAgentGuide)
        XCTAssertTrue(AppSettings(userDefaults: defaults).hasDismissedAgentGuide, "persisted")

        controller.toggleAgentGuide()
        XCTAssertFalse(controller.agentGuideBanner.isHidden)
        XCTAssertFalse(services.settings.hasDismissedAgentGuide)
        controller.guideButton.performClick(nil)
        XCTAssertTrue(controller.agentGuideBanner.isHidden)
    }

    // MARK: 7. Voice catalog tab

    func testVoiceCatalogRendersFiltersDownloadsCancelsRetriesAndRemoves() async throws {
        let transport = OfflineUITransport()
        let models = try tempDirectory("catalog")
        let services = try makeServices(models: models, transport: transport)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }

        XCTAssertEqual(voices.window?.title, "Voices & Models")
        XCTAssertEqual(voices.tabView.numberOfTabViewItems, 3)
        XCTAssertEqual(voices.catalogRows.count, 10)
        XCTAssertEqual(voices.visibleCatalogVoiceIDs.count, 10)
        for row in voices.catalogRows {
            XCTAssertTrue(row.licenseLabel.stringValue.contains(row.entry.licenseName))
            XCTAssertTrue(row.lineageLabel.stringValue.contains(row.entry.lineageSummary))
            XCTAssertTrue(row.sourceLabel.stringValue.contains(row.entry.sourceLabel))
            XCTAssertEqual(row.stateLabel.stringValue, "Not installed")
            XCTAssertEqual(row.previewButton.title, "Online Sample")
        }
        XCTAssertTrue(transport.fetchedURLs.isEmpty && transport.downloadedURLs.isEmpty, "browsing is offline")

        voices.catalogSearchField.stringValue = "cori"
        voices.applyCatalogFilter()
        XCTAssertEqual(voices.visibleCatalogVoiceIDs, ["en_GB-cori-medium"])
        voices.catalogSearchField.stringValue = ""
        voices.catalogFilterControl.selectedSegment = 1
        voices.applyCatalogFilter()
        XCTAssertEqual(voices.visibleCatalogVoiceIDs, [], "nothing installed yet")
        voices.catalogFilterControl.selectedSegment = 0
        voices.applyCatalogFilter()

        // Unacknowledged: buttons disabled, and a direct call is refused by VoiceManager.
        let lj = try entry("en_US-ljspeech-medium")
        seedCatalogDownload(transport, lj)
        let ljRow = try XCTUnwrap(voices.rowView(for: lj.id))
        XCTAssertEqual(voices.catalogAcknowledgeCheckbox.state, .off)
        XCTAssertFalse(ljRow.downloadButton.isEnabled)
        XCTAssertFalse(voices.catalogAcknowledgeWarningLabel.isHidden)
        voices.download(voiceID: lj.id)
        XCTAssertEqual(ljRow.stateLabel.stringValue, "Failed")
        XCTAssertTrue(ljRow.errorLabel.stringValue.contains("Confirm"))
        XCTAssertTrue(transport.downloadedURLs.isEmpty, "no request without acknowledgment")

        // Acknowledge, then retry: progress, verification, install.
        voices.catalogAcknowledgeCheckbox.performClick(nil)
        XCTAssertTrue(services.settings.hasAcknowledgedSeparateModels)
        XCTAssertTrue(voices.catalogAcknowledgeWarningLabel.isHidden)
        XCTAssertEqual(ljRow.primaryRole, .retry)
        XCTAssertTrue(ljRow.downloadButton.isEnabled)
        var sawProgress = false
        let watcher = services.voiceManager.$states.sink { states in
            if case let .downloading(_, received, _)? = states[lj.id], received > 0 { sawProgress = true }
        }
        ljRow.downloadButton.performClick(nil)
        XCTAssertEqual(ljRow.primaryRole, .cancel)
        await services.voiceManager.waitForDownload(voiceID: lj.id)
        watcher.cancel()
        XCTAssertTrue(sawProgress, "live progress was published")
        XCTAssertTrue(ljRow.stateLabel.stringValue.hasPrefix("Installed"), ljRow.stateLabel.stringValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("\(lj.id).onnx").path))
        XCTAssertFalse(ljRow.useButton.isHidden)
        XCTAssertEqual(ljRow.removeButton.title, "Remove")
        XCTAssertEqual(ljRow.previewButton.title, "Preview")
        voices.catalogFilterControl.selectedSegment = 1
        voices.applyCatalogFilter()
        XCTAssertEqual(voices.visibleCatalogVoiceIDs, [lj.id])
        voices.catalogFilterControl.selectedSegment = 2
        voices.applyCatalogFilter()
        XCTAssertEqual(voices.visibleCatalogVoiceIDs.count, 9)
        voices.catalogFilterControl.selectedSegment = 0
        voices.applyCatalogFilter()

        XCTAssertTrue(services.coordinator.availableVoices.contains { $0.id == lj.id })
        voices.useVoice(voiceID: lj.id)
        XCTAssertEqual(services.coordinator.selectedVoiceID, lj.id)
        XCTAssertTrue(ljRow.stateLabel.stringValue.contains("In Use"))

        // Cancel mid-download cleans up.
        let joe = try entry("en_US-joe-medium")
        seedCatalogDownload(transport, joe)
        transport.blockDownloads(endingWith: "\(joe.id).onnx")
        let joeRow = try XCTUnwrap(voices.rowView(for: joe.id))
        voices.performPrimaryAction(voiceID: joe.id)
        try await waitUntil {
            if case let .downloading(_, received, _)? = services.voiceManager.states[joe.id] { return received > 0 }
            return false
        }
        XCTAssertEqual(joeRow.primaryRole, .cancel)
        XCTAssertEqual(joeRow.downloadButton.title, "Cancel")
        XCTAssertFalse(joeRow.progressIndicator.superview?.isHidden ?? true, "progress bar visible while downloading")
        XCTAssertTrue(joeRow.progressLabel.stringValue.contains("%"))
        voices.performPrimaryAction(voiceID: joe.id)
        XCTAssertEqual(services.voiceManager.states[joe.id], .notInstalled)
        XCTAssertEqual(joeRow.stateLabel.stringValue, "Not installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent(".staging").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("\(joe.id).onnx").path))
        transport.blockDownloads(endingWith: nil)

        // Failure, then Retry succeeds.
        let sam = try entry("en_US-sam-medium")
        seedCatalogDownload(transport, sam)
        transport.failOnce(sam.modelURL.absoluteString)
        let samRow = try XCTUnwrap(voices.rowView(for: sam.id))
        voices.download(voiceID: sam.id)
        await services.voiceManager.waitForDownload(voiceID: sam.id)
        XCTAssertEqual(samRow.stateLabel.stringValue, "Failed")
        XCTAssertTrue(samRow.errorLabel.stringValue.contains("Simulated"))
        XCTAssertEqual(samRow.downloadButton.title, "Retry")
        samRow.downloadButton.performClick(nil)
        await services.voiceManager.waitForDownload(voiceID: sam.id)
        XCTAssertTrue(samRow.stateLabel.stringValue.hasPrefix("Installed"))

        // Remove deletes managed files.
        voices.removeVoice(voiceID: lj.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("\(lj.id).onnx").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("\(lj.id).onnx.json").path))
        XCTAssertEqual(ljRow.stateLabel.stringValue, "Not installed")

        // Online samples are fetched only on explicit click.
        XCTAssertTrue(transport.fetchedURLs.isEmpty)
        voices.previewVoice(voiceID: joe.id)
        try await waitUntil { voices.catalogStatusLabel.stringValue.hasPrefix("Could not play") }
        XCTAssertEqual(transport.fetchedURLs, [try XCTUnwrap(joe.sampleAudioURL)], "exactly one explicit sample fetch")
        XCTAssertEqual(voices.catalogStatusLabel.textColor, .systemRed, "an unavailable sample shows an inline error")
        for url in transport.downloadedURLs { XCTAssertEqual(url.host, "huggingface.co") }
    }

    // MARK: 8. Hugging Face link tab

    private let hfRepo = "https://huggingface.co/rhasspy/piper-voices"
    private let hfDir = "en/en_US/ljspeech/medium"
    private let hfVoice = "en_US-ljspeech-medium"

    private func seedDirectHF(_ transport: OfflineUITransport) {
        let base = "\(hfRepo)/resolve/main/\(hfDir)"
        transport.respond("\(base)/\(hfVoice).onnx.json", uiConfigJSON())
        transport.respond("\(base)/MODEL_CARD", text: """
        # Model card for ljspeech (medium)

        * Language: en_US (English, United States)

        ## Dataset

        * Name: LJSpeech
        * License: Public domain

        ## Training

        Trained from scratch.
        """)
        transport.respond("https://huggingface.co/api/models/rhasspy/piper-voices/tree/main/\(hfDir)", json: [
            ["type": "file", "path": "\(hfDir)/\(hfVoice).onnx", "size": 63_531_379, "lfs": ["size": 63_531_379]],
            ["type": "file", "path": "\(hfDir)/\(hfVoice).onnx.json", "size": 4_800],
            ["type": "file", "path": "\(hfDir)/MODEL_CARD", "size": 400],
        ])
        transport.respond("https://huggingface.co/api/models/rhasspy/piper-voices",
                          json: ["cardData": ["license": "mit"], "siblings": []])
    }

    func testHuggingFaceTabInspectsWithoutWeightsAndGatesDownloadOnAcknowledgment() async throws {
        let transport = OfflineUITransport()
        let models = try tempDirectory("hf")
        seedDirectHF(transport)
        let services = try makeServices(models: models, transport: transport)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }
        voices.selectTab(.huggingFace)
        XCTAssertEqual(voices.selectedTab, .huggingFace)
        XCTAssertTrue(voices.hfResultCard.isHidden)
        XCTAssertEqual(voices.hfURLField.placeholderString, "https://huggingface.co/<owner>/<repo>/resolve/main/.../voice.onnx")

        let link = "https://huggingface.co/rhasspy/piper-voices/blob/main/\(hfDir)/\(hfVoice).onnx"
        await voices.inspectHuggingFaceURL(link)
        let model = try XCTUnwrap(voices.resolvedModel)
        XCTAssertEqual(model.id, hfVoice)
        XCTAssertFalse(voices.hfResultCard.isHidden)
        XCTAssertTrue(voices.hfErrorLabel.isHidden)
        XCTAssertEqual(voices.hfRepoValue.stringValue, "rhasspy/piper-voices")
        XCTAssertEqual(voices.hfSizeValue.stringValue, CuratedVoiceCatalog.formattedSize(63_531_379))
        XCTAssertTrue(voices.hfLicenseValue.stringValue.contains("Public domain"))
        XCTAssertTrue(voices.hfSourceValue.stringValue.contains("huggingface.co"))
        XCTAssertEqual(voices.hfLineageValue.stringValue, "Trained from scratch.")
        XCTAssertEqual(voices.hfSampleRateValue.stringValue, "22050 Hz")
        XCTAssertFalse(voices.hfWarningsBox.isHidden, "dataset-only license reminder is shown")
        XCTAssertFalse(voices.hfWarningsLabel.stringValue.isEmpty)
        XCTAssertTrue(transport.downloadedURLs.isEmpty, "inspection never downloads")
        assertNoWeightsFetched(transport)

        // Gate: unchecked → disabled, and a forced call is refused without any request.
        XCTAssertEqual(voices.hfAcknowledgeCheckbox.state, .off)
        XCTAssertFalse(voices.hfDownloadButton.isEnabled)
        voices.downloadResolvedModel()
        XCTAssertTrue(transport.downloadedURLs.isEmpty)
        XCTAssertTrue(voices.hfInstallStatusLabel.stringValue.contains("Confirm"))
        XCTAssertFalse(voices.hfRetryButton.isHidden)
        XCTAssertFalse(voices.hfRetryButton.isEnabled)

        voices.hfAcknowledgeCheckbox.performClick(nil)
        XCTAssertTrue(voices.hfRetryButton.isEnabled)
        transport.respond(model.modelURL.absoluteString, uiFakeModel)
        voices.hfRetryButton.performClick(nil)
        XCTAssertFalse(voices.hfCancelButton.isHidden, "cancel is offered while downloading")
        await services.voiceManager.waitForDownload(voiceID: model.id)
        XCTAssertTrue(voices.hfInstallStatusLabel.stringValue.hasPrefix("Installed"), voices.hfInstallStatusLabel.stringValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("\(hfVoice).onnx").path))
        XCTAssertEqual(transport.downloadedURLs.first, model.modelURL)

        // A new inspection resets the per-link acknowledgment.
        await voices.inspectHuggingFaceURL(link)
        XCTAssertEqual(voices.hfAcknowledgeCheckbox.state, .off)

        // Ambiguous folder → clear error.
        transport.respond("https://huggingface.co/api/models/o/r/tree/main/two", json: [
            ["type": "file", "path": "two/a.onnx"], ["type": "file", "path": "two/a.onnx.json"],
            ["type": "file", "path": "two/b.onnx"], ["type": "file", "path": "two/b.onnx.json"],
        ])
        await voices.inspectHuggingFaceURL("https://huggingface.co/o/r/tree/main/two")
        XCTAssertNil(voices.resolvedModel)
        XCTAssertTrue(voices.hfResultCard.isHidden)
        XCTAssertFalse(voices.hfErrorLabel.isHidden)
        XCTAssertTrue(voices.hfErrorLabel.stringValue.contains("more than one voice"), voices.hfErrorLabel.stringValue)
        XCTAssertTrue(voices.hfErrorLabel.stringValue.contains("two/a.onnx"))
        XCTAssertTrue(voices.hfErrorLabel.stringValue.contains("Open the specific voice"))

        // Non-Piper repository → clear error with recovery.
        transport.respond("https://huggingface.co/api/models/o/llm?blobs=true", json: ["siblings": [
            ["rfilename": "config.json"], ["rfilename": "model.safetensors"], ["rfilename": "pytorch_model.bin"],
        ]])
        await voices.inspectHuggingFaceURL("https://huggingface.co/o/llm")
        XCTAssertFalse(voices.hfErrorLabel.isHidden)
        XCTAssertTrue(voices.hfErrorLabel.stringValue.contains("No compatible Piper voice"), voices.hfErrorLabel.stringValue)
        XCTAssertTrue(voices.hfErrorLabel.stringValue.contains("Piper"))

        // Non-Hugging Face host never leaves the machine.
        let before = transport.fetchedURLs.count
        await voices.inspectHuggingFaceURL("https://example.com/voice.onnx")
        XCTAssertFalse(voices.hfErrorLabel.isHidden)
        XCTAssertEqual(transport.fetchedURLs.count, before)
        assertNoWeightsFetched(transport)
    }

    // MARK: 9. Local files & diagnostics

    func testLocalFilesTabDiagnosticsLinkInPlaceAndImportCopy() async throws {
        let models = try tempDirectory("managed")
        let external = try tempDirectory("external")
        try uiFakeModel.write(to: models.appendingPathComponent("orphan.onnx"))
        let services = try makeServices(models: models)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }
        voices.selectTab(.localFiles)

        XCTAssertEqual(voices.modelsPathLabel.stringValue, models.path)
        XCTAssertFalse(voices.modelsPathLabel.stringValue.contains(".app/"))
        XCTAssertTrue(voices.manualInstructionsLabel.stringValue.contains("<voice>.onnx.json"))
        XCTAssertTrue(voices.manualInstructionsLabel.stringValue.contains(models.path))

        let orphan = try XCTUnwrap(voices.displayedDiagnosticIssues.first { $0.id == "orphan.onnx#orphan-model" })
        XCTAssertEqual(orphan.severity, .error)
        XCTAssertEqual(orphan.title, "Missing config file")
        XCTAssertTrue(voices.diagnosticsContainer.arrangedSubviews.contains {
            $0.accessibilityIdentifier() == "diagnostic.\(orphan.id)" && ($0.accessibilityLabel() ?? "").hasPrefix("Error")
        })

        // Link in place: nothing copied, voice registered.
        let linkedModel = try writeFixture(named: "en_US-linked-medium", in: external)
        let linked = try XCTUnwrap(voices.linkLocalModel(at: linkedModel))
        XCTAssertEqual(linked.installedModelURL, linkedModel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("en_US-linked-medium.onnx").path))
        XCTAssertTrue(services.settings.linkedModelPaths.contains(linkedModel.path))
        XCTAssertEqual(services.voiceManager.states["en_US-linked-medium"],
                       .installed(modelURL: linkedModel, isLinkedExternal: true), "registered in place")
        XCTAssertTrue(voices.localResultLabel.stringValue.contains("Nothing was copied"))
        XCTAssertTrue(voices.localResultLabel.stringValue.contains("MODEL_CARD"), "missing card is called out")
        XCTAssertTrue(voices.linkedModelsContainer.arrangedSubviews.contains { row in
            (row as? NSStackView)?.arrangedSubviews.contains { $0.accessibilityIdentifier() == "unlinkModelButton.0" } ?? false
        })

        // Import (copy): atomic copy into the managed folder, originals preserved, warning surfaced.
        let source = try tempDirectory("source")
        let importModel = try writeFixture(named: "en_US-copied-medium", in: source)
        let imported = try XCTUnwrap(voices.importLocalModel(at: importModel))
        XCTAssertEqual(imported.installedModelURL.deletingLastPathComponent().standardizedFileURL, models.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("en_US-copied-medium.onnx").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("en_US-copied-medium.onnx.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: importModel.path), "original preserved")
        XCTAssertTrue(imported.warnings.contains { $0.contains("MODEL_CARD") })
        XCTAssertEqual(voices.localResultLabel.textColor, .systemOrange)
        XCTAssertFalse((try FileManager.default.contentsOfDirectory(atPath: models.path)).contains { $0.hasPrefix(".import-") },
                       "no staging leftovers")

        // Invalid import → actionable error.
        let broken = source.appendingPathComponent("en_US-broken-medium.onnx")
        try uiFakeModel.write(to: broken)
        XCTAssertNil(voices.importLocalModel(at: broken))
        XCTAssertEqual(voices.localResultLabel.textColor, .systemRed)
        XCTAssertTrue(voices.localResultLabel.stringValue.contains(".onnx.json"), voices.localResultLabel.stringValue)

        // Fix the orphan and rescan.
        try uiConfigJSON().write(to: models.appendingPathComponent("orphan.onnx.json"))
        voices.rescanDiagnosticsButton.performClick(nil)
        XCTAssertFalse(voices.displayedDiagnosticIssues.contains { $0.id == orphan.id })

        // Unlink never touches the file.
        voices.unlinkModel(path: linkedModel.path)
        XCTAssertTrue(services.settings.linkedModelPaths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkedModel.path))
        XCTAssertNil(services.voiceManager.states["en_US-linked-medium"], "unlinked voice is no longer registered")
    }

    // MARK: 10. Settings editing & reset

    func testSettingsEditPersistAndReset() async throws {
        let (defaults, _) = try makeDefaults()
        let services = try makeServices(defaults: defaults)
        let settingsWindow = SettingsWindowController(services: services)
        addTeardownBlock { @MainActor in settingsWindow.window?.close() }
        let inbox = try tempDirectory("inbox")

        XCTAssertEqual(settingsWindow.window?.title, "Settings")
        XCTAssertEqual(settingsWindow.inboxEnabledCheckbox.state, .off, "background input is off by default")
        XCTAssertFalse(services.isInboxActive)
        XCTAssertEqual(settingsWindow.inboxStatusLabel.stringValue, "Status: Off")
        XCTAssertTrue(allText(in: settingsWindow.window?.contentView).contains(SettingsWindowController.backgroundNote))
        XCTAssertTrue(allText(in: settingsWindow.window?.contentView).contains(SettingsWindowController.bloopNote))
        XCTAssertTrue(settingsWindow.cliUsageLabel.stringValue.contains("local-tts-cli"))

        settingsWindow.defaultSpeedSlider.doubleValue = 1.25
        send(settingsWindow.defaultSpeedSlider)
        settingsWindow.highlightCheckbox.performClick(nil)
        settingsWindow.autoResumeCheckbox.performClick(nil)
        XCTAssertFalse(services.coordinator.autoResumeOnOutputChange, "auto-resume flows to the coordinator")

        settingsWindow.commitInboxPath(inbox.path)
        settingsWindow.inboxEnabledCheckbox.performClick(nil)
        XCTAssertTrue(services.settings.backgroundInputEnabled)
        XCTAssertTrue(services.isInboxActive)
        XCTAssertTrue(settingsWindow.inboxStatusLabel.stringValue.hasPrefix("Status: Active"))
        settingsWindow.queueModePopup.selectItem(at: 1)
        send(settingsWindow.queueModePopup)
        settingsWindow.autoDeleteCheckbox.performClick(nil)

        settingsWindow.bloopIntervalSlider.doubleValue = 4.0
        send(settingsWindow.bloopIntervalSlider)
        settingsWindow.bloopVolumeSlider.doubleValue = 0.3
        send(settingsWindow.bloopVolumeSlider)
        settingsWindow.bloopEnabledCheckbox.performClick(nil)

        let custom = try tempDirectory("custom-models")
        settingsWindow.setModelsFolder(custom)
        XCTAssertEqual(services.voiceManager.modelsDirectory.standardizedFileURL, custom.standardizedFileURL)
        settingsWindow.setModelsFolder(URL(fileURLWithPath: "/Applications/LocalTTS.app/Contents/Resources"))
        XCTAssertEqual(services.settings.customModelsDirectory, custom.path, "folders inside an app bundle are refused")

        let fresh = AppSettings(userDefaults: defaults)
        XCTAssertEqual(fresh.defaultSpeed, 1.25, accuracy: 0.001)
        XCTAssertFalse(fresh.highlightReadingPosition)
        XCTAssertFalse(fresh.autoResumeOnOutputChange)
        XCTAssertTrue(fresh.backgroundInputEnabled)
        XCTAssertEqual(fresh.backgroundInboxPath, inbox.path)
        XCTAssertEqual(fresh.backgroundQueueMode, .queueAfterCurrent)
        XCTAssertFalse(fresh.backgroundAutoDeleteProcessed)
        XCTAssertEqual(fresh.statusBloopIntervalSeconds, 4.0, accuracy: 0.001)
        XCTAssertEqual(fresh.statusBloopVolume, 0.3, accuracy: 0.001)
        XCTAssertFalse(fresh.statusBloopEnabled)
        XCTAssertEqual(fresh.customModelsDirectory, custom.path)

        settingsWindow.applyDefaultsButton.performClick(nil)
        XCTAssertEqual(services.coordinator.speed, 1.25, accuracy: 0.001)

        settingsWindow.resetToDefaults()
        XCTAssertFalse(services.settings.backgroundInputEnabled)
        XCTAssertFalse(services.isInboxActive)
        XCTAssertEqual(settingsWindow.inboxEnabledCheckbox.state, .off)
        XCTAssertEqual(settingsWindow.defaultSpeedSlider.doubleValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(settingsWindow.bloopEnabledCheckbox.state, .on)
        let afterReset = AppSettings(userDefaults: defaults)
        XCTAssertFalse(afterReset.backgroundInputEnabled)
        XCTAssertNil(afterReset.customModelsDirectory)
        XCTAssertEqual(afterReset.backgroundQueueMode, .interruptCurrent)
    }

    // MARK: 11. Thinking bloop badge

    func testThinkingBadgeAppearsOnlyOnAffirmativeSignalAndClickSilences() async throws {
        let services = try makeServices()
        let controller = makeController(services)
        services.settings.statusBloopIntervalSeconds = 1.5

        XCTAssertTrue(controller.thinkingBadge.isHidden, "silent by default")
        XCTAssertEqual(services.statusBloop.bloopCount, 0)
        XCTAssertTrue(controller.inboxStatusBadge.isHidden, "inbox badge only when the inbox is on")

        services.setThinkingSignal(true)
        XCTAssertTrue(services.isThinkingSignalActive)
        XCTAssertFalse(controller.thinkingBadge.isHidden)
        XCTAssertEqual(services.statusBloop.bloopCount, 1)

        controller.thinkingBadge.performClick(nil)
        XCTAssertFalse(services.isThinkingSignalActive)
        XCTAssertTrue(controller.thinkingBadge.isHidden)
        let frozen = services.statusBloop.bloopCount
        try await Task.sleep(for: .milliseconds(1_700))
        XCTAssertEqual(services.statusBloop.bloopCount, frozen, "no more pulses after silencing")

        services.settings.statusBloopEnabled = false
        services.setThinkingSignal(true)
        XCTAssertTrue(controller.thinkingBadge.isHidden, "disabled bloop ignores signals")
        XCTAssertEqual(services.statusBloop.bloopCount, frozen)
    }

    // MARK: 12. VoiceOver accessibility audit

    private func allSubviews(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func allText(in view: NSView?) -> String {
        allSubviews(of: view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
    }

    /// Interactive controls a VoiceOver user can reach (labels and AppKit-private scroller parts excluded).
    private func interactiveControls(in view: NSView?) -> [NSControl] {
        allSubviews(of: view).compactMap { $0 as? NSControl }.filter { control in
            if control is NSScroller || control is NSImageView { return false } // decorative images are not interactive
            if NSStringFromClass(type(of: control)).hasPrefix("_") { return false }
            if let field = control as? NSTextField, !(control is NSSearchField), !field.isEditable { return false }
            return true
        }
    }

    private func auditControls(_ root: NSView?, context: String, file: StaticString = #filePath, line: UInt = #line) -> Int {
        let controls = interactiveControls(in: root)
        for control in controls {
            let name = "\(context): \(type(of: control)) \((control as? NSButton)?.title ?? control.stringValue)"
            XCTAssertFalse(control.accessibilityIdentifier().isEmpty, "missing identifier — \(name)", file: file, line: line)
            XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true, "missing label — \(name)", file: file, line: line)
        }
        return controls.count
    }

    func testAccessibilityAuditAcrossAllWindows() async throws {
        let services = try makeServices()
        let controller = makeController(services)
        XCTAssertGreaterThanOrEqual(auditControls(controller.window?.contentView, context: "Main"), 16)
        XCTAssertFalse(controller.textView.accessibilityLabel()?.isEmpty ?? true)
        XCTAssertEqual(controller.textView.accessibilityIdentifier(), "ttsTextEditor")

        XCTAssertGreaterThanOrEqual(auditControls(controller.onboardingWindowController.window?.contentView,
                                                  context: "Onboarding"), 5)

        let voices = controller.voicesWindowController
        var voiceControls = 0
        for tab in VoiceCatalogWindowController.Tab.allCases {
            voices.selectTab(tab)
            voiceControls += auditControls(voices.tabView.tabViewItem(at: tab.rawValue).view, context: "Voices/\(tab.title)")
        }
        XCTAssertGreaterThanOrEqual(voiceControls, 10 * 4 + 10)

        XCTAssertGreaterThanOrEqual(auditControls(controller.settingsWindowController.window?.contentView,
                                                  context: "Settings"), 20)

        // Every button anywhere has a label (no icon-only mystery buttons).
        let windows = [controller.window, controller.onboardingWindowController.window, voices.window,
                       controller.settingsWindowController.window]
        for window in windows {
            for button in interactiveControls(in: window?.contentView).compactMap({ $0 as? NSButton }) {
                XCTAssertFalse((button.accessibilityLabel() ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }

        // Main window: explicit, closed, nil-free nextKeyView loop through every key control.
        let start = controller.enginePopup
        var visited: [NSView] = [start]
        var cursor = start.nextKeyView
        while let view = cursor, view !== start, visited.count < 64 {
            visited.append(view)
            cursor = view.nextKeyView
        }
        XCTAssertTrue(cursor === start, "the key view loop returns to its start")
        for view in controller.keyViewOrder {
            XCTAssertTrue(visited.contains { $0 === view }, "\(view.accessibilityIdentifier()) is in the loop")
        }
        XCTAssertTrue(controller.window?.initialFirstResponder === controller.textView)
    }

    // MARK: Menus

    func testMenusExposeShortcutsForEveryCommand() async throws {
        let services = try makeServices()
        let controller = makeController(services)
        let menu = MenuBuilder.buildMainMenu(target: controller)
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)
        func item(_ title: String) -> NSMenuItem? { items.first { $0.title == title && !$0.isHidden } }

        let expectations: [(String, String, NSEvent.ModifierFlags)] = [
            ("Open Text File…", "o", [.command]), ("Import Local Model…", "i", [.command, .shift]),
            ("Play", "\r", [.command]), ("Pause / Resume", "p", [.command, .shift]), ("Stop", ".", [.command]),
            ("Faster", "+", [.command]), ("Slower", "-", [.command]), ("Reset Speed", "0", [.command]),
            ("Clear Text", "k", [.command]), ("Stop Thinking Bloop", "t", [.command, .option]),
            ("Manage Voices & Models…", "v", [.command, .shift]), ("Reload Voices", "r", [.command, .shift]),
            ("Local TTS Quick Guide", "?", [.command, .shift]), ("Settings…", ",", [.command]),
        ]
        for (title, key, modifiers) in expectations {
            let menuItem = try XCTUnwrap(item(title), title)
            XCTAssertEqual(menuItem.keyEquivalent, key, title)
            XCTAssertEqual(menuItem.keyEquivalentModifierMask, modifiers, title)
            XCTAssertTrue(menuItem.target === controller, title)
        }
        XCTAssertNotNil(item("Previous Sentence"))
        XCTAssertNotNil(item("Next Sentence"))
        XCTAssertNotNil(item("Set Up Voice Model…"))
        for title in ["Undo", "Redo", "Cut", "Copy", "Paste", "Select All", "Quit Local TTS"] {
            XCTAssertNotNil(item(title), title)
        }
    }

    // MARK: 13. Reactive settings & linked-model visibility regressions

    func testBackgroundInboxAndCustomDirectoryReactImmediatelyToSettingsChanges() async throws {
        let services = try makeServices()
        let inbox = try tempDirectory("reactive-inbox")
        let customModels = try tempDirectory("reactive-models")

        XCTAssertFalse(services.isInboxActive)
        XCTAssertFalse(services.inboxChannel.isRunning)

        // Mutating settings directly must activate/stop the inbox without calling reconcileInboxState().
        services.settings.backgroundInboxPath = inbox.path
        services.settings.backgroundInputEnabled = true
        XCTAssertTrue(services.isInboxActive)
        XCTAssertTrue(services.inboxChannel.isRunning)
        XCTAssertNil(services.inboxErrorMessage)

        services.settings.backgroundInputEnabled = false
        XCTAssertFalse(services.isInboxActive)
        XCTAssertFalse(services.inboxChannel.isRunning)

        // Changing customModelsDirectory must immediately update voiceManager.modelsDirectory.
        services.settings.customModelsDirectory = customModels.path
        XCTAssertEqual(services.voiceManager.modelsDirectory.standardizedFileURL, customModels.standardizedFileURL)

        services.settings.customModelsDirectory = nil
        XCTAssertEqual(
            services.voiceManager.modelsDirectory.standardizedFileURL,
            AppSettings.defaultManagedModelsDirectory.standardizedFileURL
        )
    }

    func testLinkedModelAppearsInCoordinatorVoicesEvenWithModelsOverride() async throws {
        let external = try tempDirectory("linked-override")
        let linkedModel = try writeFixture(named: "en_US-override-medium", in: external)
        let services = try makeServices()

        // Direct linkExistingLocalModel path.
        try services.linkExistingLocalModel(at: linkedModel)
        XCTAssertTrue(services.coordinator.availableVoices.contains { $0.id == "en_US-override-medium" })
        XCTAssertEqual(services.coordinator.selectedVoiceID, "en_US-override-medium")

        // Removing via settings mutation must immediately drop the voice from the engine/coordinator.
        services.settings.linkedModelPaths = []
        XCTAssertFalse(services.coordinator.availableVoices.contains { $0.id == "en_US-override-medium" })

        // Re-adding via settings mutation alone must immediately expose the voice again.
        services.settings.linkedModelPaths = [linkedModel.path]
        XCTAssertTrue(services.coordinator.availableVoices.contains { $0.id == "en_US-override-medium" })
    }

    func testHuggingFaceURLFieldEditInvalidatesStaleResultAndDetectsCollisions() async throws {
        let transport = OfflineUITransport()
        let models = try tempDirectory("hf-collision")
        seedDirectHF(transport)
        let services = try makeServices(models: models, transport: transport)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }
        voices.selectTab(.huggingFace)

        let link = "https://huggingface.co/rhasspy/piper-voices/blob/main/\(hfDir)/\(hfVoice).onnx"
        await voices.inspectHuggingFaceURL(link)
        XCTAssertNotNil(voices.resolvedModel)
        voices.hfAcknowledgeCheckbox.performClick(nil)
        XCTAssertTrue(voices.hfDownloadButton.isEnabled)

        // Editing the URL field must invalidate the prior resolved card and acknowledgment.
        voices.hfURLField.stringValue = "https://huggingface.co/other/repo"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: voices.hfURLField)
        XCTAssertNil(voices.resolvedModel)
        XCTAssertTrue(voices.hfResultCard.isHidden)
        XCTAssertEqual(voices.hfAcknowledgeCheckbox.state, .off)
        XCTAssertFalse(voices.hfDownloadButton.isEnabled)

        // Installing a different voice with the same basename shows an explicit collision prompt.
        _ = try writeFixture(named: hfVoice, in: models)
        services.refreshModelsAndDiagnostics()
        await voices.inspectHuggingFaceURL(link)
        XCTAssertEqual(voices.hfDownloadButton.title, "Replace Existing")
        XCTAssertTrue(voices.hfInstallStatusLabel.stringValue.contains("A different voice named '\(hfVoice)'"))
        XCTAssertFalse(voices.hfDownloadButton.isEnabled)
        voices.hfAcknowledgeCheckbox.performClick(nil)
        XCTAssertTrue(voices.hfDownloadButton.isEnabled)
    }

    func testDiagnosticsAccessibilityLabelIncludesRecoverySuggestionAndRetryPreservesExternalUtterance() async throws {
        let models = try tempDirectory("diag-a11y")
        try uiFakeModel.write(to: models.appendingPathComponent("orphan.onnx"))
        let services = try makeServices(models: models)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }
        voices.selectTab(.localFiles)

        let orphan = try XCTUnwrap(voices.displayedDiagnosticIssues.first { $0.id == "orphan.onnx#orphan-model" })
        let row = try XCTUnwrap(voices.diagnosticsContainer.arrangedSubviews.first {
            $0.accessibilityIdentifier() == "diagnostic.\(orphan.id)"
        })
        XCTAssertTrue((row.accessibilityLabel() ?? "").contains(orphan.recoverySuggestion))

        // Retry after a failed external utterance must retry that utterance (not overwrite with editor text).
        let main = makeController(services)
        main.textView.string = "Editor text that should not be retried"
        services.coordinator.speakExternal("External update", speedOverride: 1.4, sourceLabel: "Background Inbox")
        XCTAssertEqual(services.coordinator.spokenText, "")
        XCTAssertTrue(services.coordinator.retryLastUtterance())
        XCTAssertEqual(services.coordinator.lastError?.title, "No Voice Model Installed")
    }

    func testHuggingFacePresetsFillWithoutNetworkAndBrowseButtonsOpenExpectedURLs() async throws {
        let transport = OfflineUITransport()
        let services = try makeServices(transport: transport)
        let voices = VoiceCatalogWindowController(services: services)
        addTeardownBlock { @MainActor in voices.window?.close() }

        var openedURLs: [URL] = []
        voices.openExternalURL = { url in
            openedURLs.append(url)
            return true
        }

        // Selecting a preset via the popup only fills the URL field and never hits the network.
        voices.selectTab(.huggingFace)
        XCTAssertEqual(voices.hfPresetPopup.numberOfItems, HuggingFaceDiscoveryLinks.commonVoicePresets.count + 1)
        let firstPreset = try XCTUnwrap(HuggingFaceDiscoveryLinks.commonVoicePresets.first)
        voices.hfPresetPopup.selectItem(at: 1)
        send(voices.hfPresetPopup)
        XCTAssertEqual(voices.hfURLField.stringValue, firstPreset.url.absoluteString)
        XCTAssertNil(voices.resolvedModel)
        XCTAssertEqual(voices.hfAcknowledgeCheckbox.state, .off)
        XCTAssertTrue(transport.fetchedURLs.isEmpty && transport.downloadedURLs.isEmpty)

        // Direct helper also clears any stale state without touching the network.
        let secondPreset = HuggingFaceDiscoveryLinks.commonVoicePresets[1]
        voices.applyCommonPreset(voiceID: secondPreset.voiceID)
        XCTAssertEqual(voices.hfURLField.stringValue, secondPreset.url.absoluteString)
        XCTAssertTrue(transport.fetchedURLs.isEmpty && transport.downloadedURLs.isEmpty)

        // Verify all browse/search/source buttons pass expected URLs to openExternalURL.
        voices.hfBrowseEnglishButton.performClick(nil)
        voices.hfBrowseAllLanguagesButton.performClick(nil)
        voices.hfSearchHuggingFaceButton.performClick(nil)
        voices.selectTab(.localFiles)
        voices.localBrowseEnglishButton.performClick(nil)
        voices.localSearchHuggingFaceButton.performClick(nil)
        voices.selectTab(.catalog)
        let firstRow = try XCTUnwrap(voices.catalogRows.first)
        firstRow.sourceButton.performClick(nil)

        XCTAssertEqual(openedURLs, [
            HuggingFaceDiscoveryLinks.piperVoicesEnglishURL,
            HuggingFaceDiscoveryLinks.piperVoicesRepoURL,
            HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL,
            HuggingFaceDiscoveryLinks.piperVoicesEnglishURL,
            HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL,
            firstRow.entry.browseFolderURL,
        ])
    }
}
