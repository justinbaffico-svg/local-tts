import AppKit

@MainActor
public enum MenuBuilder {
    public static func buildMainMenu(target: MainWindowController) -> NSMenu {
        let main = NSMenu()

        let app = NSMenu(title: "Local TTS")
        app.addItem(withTitle: "About Local TTS", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        add("Settings…", #selector(MainWindowController.openSettingsWindow), ",", to: app, target: target)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Local TTS", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
                                     keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Local TTS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        attach(app, to: main)

        let file = NSMenu(title: "File")
        add("Open Text File…", #selector(MainWindowController.openTextFile), "o", to: file, target: target)
        add("Import Local Model…", #selector(MainWindowController.importLocalModelFromMenu), "i", [.command, .shift],
            to: file, target: target)
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        attach(file, to: main)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        attach(edit, to: main)

        let playback = NSMenu(title: "Playback")
        add("Play", #selector(MainWindowController.playCurrentText), "\r", to: playback, target: target)
        add("Pause / Resume", #selector(MainWindowController.pauseOrResume), "p", [.command, .shift], to: playback, target: target)
        add("Stop", #selector(MainWindowController.stopPlayback), ".", to: playback, target: target)
        playback.addItem(.separator())
        add("Previous Sentence", #selector(MainWindowController.skipPreviousSegment), arrow(NSLeftArrowFunctionKey),
            [.command, .option], to: playback, target: target)
        add("Next Sentence", #selector(MainWindowController.skipNextSegment), arrow(NSRightArrowFunctionKey),
            [.command, .option], to: playback, target: target)
        playback.addItem(.separator())
        add("Faster", #selector(MainWindowController.increaseSpeed), "+", to: playback, target: target)
        let fasterAlias = add("Faster", #selector(MainWindowController.increaseSpeed), "=", to: playback, target: target)
        fasterAlias.isHidden = true
        fasterAlias.allowsKeyEquivalentWhenHidden = true
        add("Slower", #selector(MainWindowController.decreaseSpeed), "-", to: playback, target: target)
        add("Reset Speed", #selector(MainWindowController.resetSpeed), "0", to: playback, target: target)
        playback.addItem(.separator())
        add("Clear Text", #selector(MainWindowController.clearText), "k", to: playback, target: target)
        add("Stop Thinking Bloop", #selector(MainWindowController.silenceThinkingSignal), "t", [.command, .option],
            to: playback, target: target)
        attach(playback, to: main)

        let voices = NSMenu(title: "Voices")
        add("Manage Voices & Models…", #selector(MainWindowController.openVoicesWindow), "v", [.command, .shift],
            to: voices, target: target)
        add("Reload Voices", #selector(MainWindowController.reloadVoices), "r", [.command, .shift], to: voices, target: target)
        voices.addItem(.separator())
        add("Set Up Voice Model…", #selector(MainWindowController.openOnboardingWindow), "", to: voices, target: target)
        attach(voices, to: main)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        attach(window, to: main)
        NSApp.windowsMenu = window

        let help = NSMenu(title: "Help")
        add("Local TTS Quick Guide", #selector(MainWindowController.toggleAgentGuide), "?", [.command, .shift],
            to: help, target: target)
        attach(help, to: main)
        NSApp.helpMenu = help
        return main
    }

    @discardableResult
    private static func add(_ title: String, _ action: Selector, _ key: String,
                            _ modifiers: NSEvent.ModifierFlags = [.command], to menu: NSMenu,
                            target: AnyObject) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }

    private static func arrow(_ key: Int) -> String {
        UnicodeScalar(UInt16(key)).map { String(Character($0)) } ?? ""
    }

    private static func attach(_ submenu: NSMenu, to main: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }
}
