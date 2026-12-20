import AppKit

@MainActor
public enum MenuBuilder {
    public static func buildMainMenu(target: MainWindowController) -> NSMenu {
        let main = NSMenu()
        let app = NSMenu(title: "Local TTS")
        app.addItem(withTitle: "About Local TTS", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Local TTS", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Local TTS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(app, to: main)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        add(edit, to: main)

        let playback = NSMenu(title: "Playback")
        playback.addItem(withTitle: "Play", action: #selector(MainWindowController.playCurrentText), keyEquivalent: "\r").target = target
        playback.addItem(withTitle: "Stop", action: #selector(MainWindowController.stopPlayback), keyEquivalent: ".").target = target
        playback.addItem(withTitle: "Clear Text", action: #selector(MainWindowController.clearText), keyEquivalent: "k").target = target
        playback.addItem(withTitle: "Reload Voices", action: #selector(MainWindowController.reloadVoices), keyEquivalent: "R").target = target
        add(playback, to: main)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        add(window, to: main)
        NSApp.windowsMenu = window
        return main
    }

    private static func add(_ submenu: NSMenu, to main: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }
}
