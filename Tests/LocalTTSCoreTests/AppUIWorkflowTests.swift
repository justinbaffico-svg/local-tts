import AppKit
import LocalTTSCore
import LocalTTSUI
import XCTest

@MainActor
final class AppUIWorkflowTests: XCTestCase {
    private func makeController(livePiper: Bool = false) throws -> MainWindowController {
        _ = NSApplication.shared
        let suite = "LocalTTS.Workflow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let registry = if livePiper {
            EngineRegistry(engines: [try installedPiper().0, KokoroEnginePlaceholder()])
        } else {
            EngineRegistry()
        }
        let coordinator = PlaybackCoordinator(registry: registry, userDefaults: defaults)
        let controller = MainWindowController(coordinator: coordinator)
        addTeardownBlock { @MainActor in
            controller.coordinator.shutdown()
            controller.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        return controller
    }

    func testPasteInsertsPlainTextAndStripsRTF() async throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard.general
        let previous: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        } ?? []
        defer {
            pasteboard.clearContents()
            if !previous.isEmpty { _ = pasteboard.writeObjects(previous) }
        }

        pasteboard.clearContents()
        pasteboard.setString("Plain line", forType: .string)
        controller.textView.paste(nil)
        XCTAssertEqual(controller.textView.string, "Plain line")

        pasteboard.clearContents()
        let attributed = NSAttributedString(string: "Rich line", attributes: [.foregroundColor: NSColor.red])
        let data = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                       documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pasteboard.setData(data, forType: .rtf)
        controller.textView.selectAll(nil)
        controller.textView.paste(nil)
        XCTAssertEqual(controller.textView.string, "Rich line")
        let color = controller.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertNotEqual(color, .red)
    }

    func testAccessibilityMetadata() async throws {
        let controller = try makeController()
        let views: [(NSView, String)] = [
            (controller.textView, "ttsTextEditor"), (controller.playButton, "playButton"),
            (controller.stopButton, "stopButton"), (controller.clearButton, "clearButton"),
            (controller.speedSlider, "speedSlider"), (controller.voicePopup, "voicePicker"),
            (controller.enginePopup, "enginePicker"),
        ]
        for (view, id) in views {
            XCTAssertEqual(view.accessibilityIdentifier(), id)
            XCTAssertFalse(view.accessibilityLabel()?.isEmpty ?? true)
        }
    }

    func testPlayAndStopButtons() async throws {
        let controller = try makeController(livePiper: true)
        controller.textView.string = "Testing the play and stop controls."
        XCTAssertTrue(controller.playButton.isEnabled)
        controller.playButton.performClick(nil)
        XCTAssertTrue([.synthesizing, .playing].contains(controller.coordinator.state))
        XCTAssertTrue(controller.playButton.isEnabled)
        XCTAssertTrue(controller.stopButton.isEnabled)
        controller.stopButton.performClick(nil)
        XCTAssertEqual(controller.coordinator.state, .stopped)
        XCTAssertFalse(controller.coordinator.audioController.isEngineRunning)
    }

    func testClearButton() async throws {
        let controller = try makeController()
        controller.textView.string = "Clear this text."
        controller.clearButton.performClick(nil)
        XCTAssertEqual(controller.textView.string, "")
        XCTAssertFalse(controller.playButton.isEnabled)
    }

    func testCoordinatorInitDrivesTheExactInjectedCoordinator() async throws {
        _ = NSApplication.shared
        let suite = "LocalTTS.Workflow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let coordinator = PlaybackCoordinator(registry: EngineRegistry(), userDefaults: defaults)
        let controller = MainWindowController(coordinator: coordinator)
        defer {
            coordinator.shutdown()
            controller.services.shutdown()
            controller.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(controller.coordinator === coordinator, "legacy init must keep the injected coordinator")
        XCTAssertFalse(controller.services.coordinator === coordinator, "the wrapper services own a separate coordinator")
        XCTAssertFalse(controller.services.settings.backgroundInputEnabled, "wrapper never inherits real preferences")
        XCTAssertFalse(controller.services.isInboxActive)

        let services = LocalTTSServices(
            userDefaults: defaults, modelsDirectories: [FileManager.default.temporaryDirectory
                .appendingPathComponent("LocalTTS-empty-\(UUID().uuidString)", isDirectory: true)],
            transport: OfflineUITransport(), includeDevWorkspaceFallback: false, playsBloopAudio: false)
        let modern = MainWindowController(services: services)
        defer {
            services.shutdown()
            modern.window?.close()
        }
        XCTAssertTrue(modern.coordinator === services.coordinator)
    }

    func testResigningActiveDoesNotInterruptSpeech() async throws {
        let controller = try makeController(livePiper: true)
        controller.textView.string = "Testing background playback."
        controller.playButton.performClick(nil)
        let started = ContinuousClock.now
        while controller.coordinator.state == .synthesizing, ContinuousClock.now - started < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.coordinator.state, .playing)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertEqual(controller.coordinator.state, .playing)
        while controller.coordinator.state == .playing, ContinuousClock.now - started < .seconds(8) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(controller.coordinator.state, .idle)
        XCTAssertNotNil(controller.coordinator.lastMetrics)
        XCTAssertFalse(controller.coordinator.audioController.isEngineRunning)
    }
}
