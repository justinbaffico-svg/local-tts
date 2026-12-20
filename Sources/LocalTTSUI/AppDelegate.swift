import AppKit

@MainActor
public final class LocalTTSAppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindow: MainWindowController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let controller = MainWindowController()
        mainWindow = controller
        NSApp.mainMenu = MenuBuilder.buildMainMenu(target: controller)
        controller.showWindow(nil)
        NSApp.activate()
        controller.focusTextEditor()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow?.showWindow(nil)
        mainWindow?.window?.makeKeyAndOrderFront(nil)
        mainWindow?.focusTextEditor()
        return false
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        mainWindow?.focusTextEditor()
    }

    public func applicationWillTerminate(_ notification: Notification) {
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
