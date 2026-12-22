import AppKit
import LocalTTSCore

@MainActor
public final class LocalTTSAppDelegate: NSObject, NSApplicationDelegate {
    public private(set) var services: LocalTTSServices?
    public private(set) var mainWindow: MainWindowController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let env = ProcessInfo.processInfo.environment
        let defaults: UserDefaults = {
            if let suite = env["LOCAL_TTS_PREFS_SUITE"], !suite.isEmpty,
               let custom = UserDefaults(suiteName: suite) {
                return custom
            }
            return .standard
        }()
        let services = LocalTTSServices(userDefaults: defaults)
        self.services = services
        let controller = MainWindowController(services: services)
        mainWindow = controller
        NSApp.mainMenu = MenuBuilder.buildMainMenu(target: controller)
        controller.showWindow(nil)
        NSApp.activate()
        controller.focusTextEditor()
        if controller.needsModelSetup {
            controller.showOnboardingWindow()
        }
        if let stateFile = env["LOCAL_TTS_STARTUP_STATE_FILE"], !stateFile.isEmpty {
            let snapshot: [String: Any] = [
                "needsModelSetup": controller.needsModelSetup,
                "voiceCount": controller.coordinator.availableVoices.count,
                "onboardingVisible": controller.onboardingWindowController.window?.isVisible ?? false,
                "inboxActive": services.isInboxActive,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: stateFile), options: [.atomic])
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow?.showWindow(nil)
        mainWindow?.window?.makeKeyAndOrderFront(nil)
        mainWindow?.focusTextEditor()
        return false
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        // Never steal focus from Voices, Settings, Onboarding, or a sheet (e.g. while typing a Hugging Face link).
        mainWindow?.focusTextEditorIfAppropriate()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        services?.shutdown()
        mainWindow?.coordinator.shutdown()
    }
}

public enum LocalTTSApplication {
    @MainActor public static func run() {
        let app = NSApplication.shared
        let delegate = LocalTTSAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
