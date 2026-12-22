import AppKit
import Combine
import LocalTTSCore

/// Editable, persisted preferences grouped into Playback, Model Storage, Background Input, and Thinking Bloop.
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    public let services: LocalTTSServices
    public let coordinator: PlaybackCoordinator
    public var settings: AppSettings { services.settings }

    public var onShowGuide: (() -> Void)?
    public var onSetUpVoice: (() -> Void)?
    public var onManageVoices: ((VoiceCatalogWindowController.Tab) -> Void)?

    public static let backgroundNote = "Deliberate local folder only. No screen reading, no OCR, no microphone, no network ports."
    public static let bloopNote = "Strictly silent unless an agent sends an affirmative thinking signal. Always stops before speech."

    // Playback defaults
    public let defaultVoicePopup = NSPopUpButton()
    public let defaultSpeedSlider = NSSlider(value: 1, minValue: AppSettings.speedRange.lowerBound,
                                             maxValue: AppSettings.speedRange.upperBound, target: nil, action: nil)
    public let defaultSpeedLabel = NSTextField(labelWithString: "1.00×")
    public let highlightCheckbox = NSButton(checkboxWithTitle: "Highlight reading position", target: nil, action: nil)
    public let autoResumeCheckbox = NSButton(checkboxWithTitle: "Auto-resume when audio output changes", target: nil, action: nil)
    public let applyDefaultsButton = NSButton()

    // Model storage
    public let modelsFolderLabel = NSTextField(wrappingLabelWithString: "")
    public let chooseModelsFolderButton = NSButton()
    public let useDefaultModelsFolderButton = NSButton()
    public let revealModelsFolderButton = NSButton()
    public let linkedModelsCountLabel = NSTextField(labelWithString: "")
    public let manageVoicesButton = NSButton()

    // Background input
    public let inboxEnabledCheckbox = NSButton(checkboxWithTitle: "Enable background inbox listener", target: nil, action: nil)
    public let inboxPathField = NSTextField()
    public let chooseInboxButton = NSButton()
    public let revealInboxButton = NSButton()
    public let queueModePopup = NSPopUpButton()
    public let autoDeleteCheckbox = NSButton(checkboxWithTitle: "Auto-delete processed files", target: nil, action: nil)
    public let inboxStatusLabel = NSTextField(wrappingLabelWithString: "")
    public let cliUsageLabel = NSTextField(wrappingLabelWithString: "")
    public let copyCLIUsageButton = NSButton()

    // Thinking bloop
    public let bloopEnabledCheckbox = NSButton(checkboxWithTitle: "Allow thinking status bloop", target: nil, action: nil)
    public let bloopIntervalSlider = NSSlider(value: 2.5, minValue: AppSettings.bloopIntervalRange.lowerBound,
                                              maxValue: AppSettings.bloopIntervalRange.upperBound, target: nil, action: nil)
    public let bloopIntervalLabel = NSTextField(labelWithString: "")
    public let bloopVolumeSlider = NSSlider(value: 0.18, minValue: AppSettings.bloopVolumeRange.lowerBound,
                                            maxValue: AppSettings.bloopVolumeRange.upperBound, target: nil, action: nil)
    public let bloopVolumeLabel = NSTextField(labelWithString: "")
    public let testBloopButton = NSButton()
    public let stopBloopButton = NSButton()

    // Footer
    public let showGuideButton = NSButton()
    public let setUpVoiceButton = NSButton()
    public let resetDefaultsButton = NSButton()

    private var subscriptions: Set<AnyCancellable> = []
    private var isReloading = false

    public init(services: LocalTTSServices, coordinator: PlaybackCoordinator? = nil) {
        self.services = services
        self.coordinator = coordinator ?? services.coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Settings"
        window.contentMinSize = NSSize(width: 520, height: 380)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("LocalTTSSettingsWindow")
        window.setAccessibilityIdentifier("settingsWindow")
        window.center()
        makeContent(in: window)
        bind()
        reloadFromSettings()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(services:)") }

    public static var cliUsageExample: String {
        """
        local-tts-cli speak "Build finished." --queue
        local-tts-cli status thinking
        local-tts-cli status idle
        """
    }

    // MARK: Layout

    private func makeContent(in window: NSWindow) {
        let (scroll, stack) = UI.scrollingStack(spacing: 10, inset: 20)
        for section in [playbackSection(), storageSection(), backgroundSection(), bloopSection(), footerSection()] {
            UI.addFullWidth(section, to: stack)
            stack.setCustomSpacing(18, after: section)
        }
        window.contentView = scroll
    }

    private func section(_ title: String, id: String, _ views: [NSView]) -> NSView {
        let header = UI.header(title)
        let body = UI.vstack([], spacing: 8)
        for view in [header] + views { UI.addFullWidth(view, to: body) }
        let box = NSBox()
        UI.makeBanner(box, content: body, tint: .secondaryLabelColor, id: id, label: title)
        return box
    }

    private func labeled(_ title: String, _ control: NSView, _ trailing: [NSView] = []) -> NSStackView {
        let label = UI.label(title)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let row = UI.hstack([label, control] + trailing)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }

    private func playbackSection() -> NSView {
        UI.identify(defaultVoicePopup, id: "defaultVoicePopup", label: "Default voice")
        defaultVoicePopup.target = self
        defaultVoicePopup.action = #selector(defaultVoiceChanged)
        UI.identify(defaultSpeedSlider, id: "defaultSpeedSlider", label: "Default speed")
        defaultSpeedSlider.isContinuous = true
        defaultSpeedSlider.target = self
        defaultSpeedSlider.action = #selector(defaultSpeedChanged)
        defaultSpeedLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        defaultSpeedLabel.setAccessibilityIdentifier("defaultSpeedLabel")
        checkbox(highlightCheckbox, id: "highlightCheckbox", action: #selector(highlightChanged),
                 help: "Tint the sentence being spoken in the editor.")
        checkbox(autoResumeCheckbox, id: "autoResumeCheckbox", action: #selector(autoResumeChanged),
                 help: "Continue speaking on the new device when headphones or speakers change.")
        UI.configure(applyDefaultsButton, title: "Apply Defaults Now", id: "applyDefaultsButton",
                     label: "Apply Defaults Now", help: "Set the main window's voice and speed to these defaults.",
                     target: self, action: #selector(applyDefaultsNow))
        return section("Playback Defaults", id: "settingsPlaybackSection", [
            labeled("Default voice:", defaultVoicePopup),
            labeled("Default speed:", defaultSpeedSlider, [defaultSpeedLabel]),
            highlightCheckbox, autoResumeCheckbox, UI.hstack([applyDefaultsButton]),
        ])
    }

    private func storageSection() -> NSView {
        modelsFolderLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        modelsFolderLabel.isSelectable = true
        modelsFolderLabel.setAccessibilityIdentifier("modelsFolderLabel")
        UI.configure(chooseModelsFolderButton, title: "Choose…", id: "chooseModelsFolderButton",
                     label: "Choose models folder", target: self, action: #selector(chooseModelsFolder))
        UI.configure(useDefaultModelsFolderButton, title: "Use Default", id: "useDefaultModelsFolderButton",
                     label: "Use default models folder", target: self, action: #selector(useDefaultModelsFolder))
        UI.configure(revealModelsFolderButton, title: "Reveal in Finder", id: "settingsRevealModelsButton",
                     label: "Reveal models folder in Finder", target: self, action: #selector(revealModelsFolder))
        linkedModelsCountLabel.setAccessibilityIdentifier("linkedModelsCountLabel")
        UI.configure(manageVoicesButton, title: "Manage in Voices…", id: "manageVoicesButton",
                     label: "Manage linked models in Voices", target: self, action: #selector(manageVoices))
        return section("Model Storage", id: "settingsStorageSection", [
            UI.wrapping("Managed models folder (always outside LocalTTS.app):",
                        font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor),
            modelsFolderLabel,
            UI.hstack([chooseModelsFolderButton, useDefaultModelsFolderButton, revealModelsFolderButton]),
            UI.hstack([linkedModelsCountLabel, UI.spacer(), manageVoicesButton]),
        ])
    }

    private func backgroundSection() -> NSView {
        let note = UI.wrapping(Self.backgroundNote, font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
        note.setAccessibilityIdentifier("backgroundInputNote")
        checkbox(inboxEnabledCheckbox, id: "inboxEnabledCheckbox", action: #selector(inboxEnabledChanged),
                 help: "Off by default. When on, LocalTTS watches one local folder for deliberate speak/status commands.")
        UI.identify(inboxPathField, id: "inboxPathField", label: "Inbox folder path")
        inboxPathField.delegate = self
        inboxPathField.target = self
        inboxPathField.action = #selector(inboxPathCommitted)
        inboxPathField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        UI.configure(chooseInboxButton, title: "Choose…", id: "chooseInboxButton", label: "Choose inbox folder",
                     target: self, action: #selector(chooseInboxFolder))
        UI.configure(revealInboxButton, title: "Reveal", id: "revealInboxButton", label: "Reveal inbox folder in Finder",
                     target: self, action: #selector(revealInbox))
        UI.identify(queueModePopup, id: "queueModePopup", label: "Queue mode",
                    help: "What happens when a new command arrives while LocalTTS is already speaking.")
        queueModePopup.removeAllItems()
        for (mode, title) in [(BackgroundQueueMode.interruptCurrent, "Interrupt current"),
                              (BackgroundQueueMode.queueAfterCurrent, "Queue after current")] {
            queueModePopup.addItem(withTitle: title)
            queueModePopup.lastItem?.representedObject = mode.rawValue
        }
        queueModePopup.target = self
        queueModePopup.action = #selector(queueModeChanged)
        checkbox(autoDeleteCheckbox, id: "autoDeleteCheckbox", action: #selector(autoDeleteChanged),
                 help: "Delete each command file after it is handled (otherwise it is moved to a processed folder).")
        inboxStatusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        inboxStatusLabel.setAccessibilityIdentifier("inboxStatusLabel")
        cliUsageLabel.stringValue = Self.cliUsageExample
        cliUsageLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        cliUsageLabel.isSelectable = true
        cliUsageLabel.setAccessibilityIdentifier("cliUsageLabel")
        UI.configure(copyCLIUsageButton, title: "Copy Example", symbol: "doc.on.doc", id: "copyCLIUsageButton",
                     label: "Copy command line example", target: self, action: #selector(copyCLIUsage))
        return section("Background Input (Opt-In, No OCR)", id: "settingsBackgroundSection", [
            note, inboxEnabledCheckbox,
            labeled("Inbox folder:", inboxPathField, [chooseInboxButton, revealInboxButton]),
            labeled("Queue mode:", queueModePopup),
            autoDeleteCheckbox, inboxStatusLabel,
            UI.wrapping("Agents and scripts can send text with the bundled command-line tool:",
                        font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor),
            cliUsageLabel, UI.hstack([copyCLIUsageButton]),
        ])
    }

    private func bloopSection() -> NSView {
        let note = UI.wrapping(Self.bloopNote, font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
        note.setAccessibilityIdentifier("bloopNote")
        checkbox(bloopEnabledCheckbox, id: "bloopEnabledCheckbox", action: #selector(bloopEnabledChanged),
                 help: "When off, thinking signals are ignored and nothing ever sounds.")
        UI.identify(bloopIntervalSlider, id: "bloopIntervalSlider", label: "Bloop interval")
        bloopIntervalSlider.isContinuous = true
        bloopIntervalSlider.target = self
        bloopIntervalSlider.action = #selector(bloopIntervalChanged)
        UI.identify(bloopVolumeSlider, id: "bloopVolumeSlider", label: "Bloop volume")
        bloopVolumeSlider.isContinuous = true
        bloopVolumeSlider.target = self
        bloopVolumeSlider.action = #selector(bloopVolumeChanged)
        for label in [bloopIntervalLabel, bloopVolumeLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        bloopIntervalLabel.setAccessibilityIdentifier("bloopIntervalLabel")
        bloopVolumeLabel.setAccessibilityIdentifier("bloopVolumeLabel")
        UI.configure(testBloopButton, title: "Test Bloop", symbol: "speaker.wave.1", id: "testBloopButton",
                     label: "Play one test bloop", target: self, action: #selector(testBloop))
        UI.configure(stopBloopButton, title: "Stop Bloop", symbol: "speaker.slash", id: "stopBloopButton",
                     label: "Stop thinking bloop", target: self, action: #selector(stopBloop))
        return section("Thinking Status Bloop", id: "settingsBloopSection", [
            note, bloopEnabledCheckbox,
            labeled("Interval:", bloopIntervalSlider, [bloopIntervalLabel]),
            labeled("Volume:", bloopVolumeSlider, [bloopVolumeLabel]),
            UI.hstack([testBloopButton, stopBloopButton]),
        ])
    }

    private func footerSection() -> NSView {
        UI.configure(showGuideButton, title: "Show Quick Guide", id: "showGuideButton", label: "Show Quick Guide",
                     target: self, action: #selector(showGuide))
        UI.configure(setUpVoiceButton, title: "Set Up Voice…", id: "settingsSetUpVoiceButton", label: "Set Up Voice",
                     target: self, action: #selector(setUpVoice))
        UI.configure(resetDefaultsButton, title: "Reset to Defaults…", id: "resetDefaultsButton", label: "Reset to Defaults",
                     help: "Restore every setting to its default. Background input turns off.",
                     target: self, action: #selector(confirmReset))
        return UI.hstack([showGuideButton, setUpVoiceButton, UI.spacer(), resetDefaultsButton])
    }

    private func checkbox(_ box: NSButton, id: String, action: Selector, help: String) {
        box.target = self
        box.action = action
        UI.identify(box, id: id, label: box.title, help: help)
    }

    // MARK: Bindings

    private func bind() {
        settings.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.reloadFromSettings() }
        }.store(in: &subscriptions)
        coordinator.$availableVoices.sink { [weak self] voices in
            self?.rebuildVoicePopup(voices)
        }.store(in: &subscriptions)
        Publishers.CombineLatest(services.$isInboxActive, services.$inboxErrorMessage)
            .sink { [weak self] active, error in self?.updateInboxStatus(active: active, error: error) }
            .store(in: &subscriptions)
    }

    private func rebuildVoicePopup(_ voices: [TTSVoice]) {
        defaultVoicePopup.removeAllItems()
        var ids = voices.map(\.id)
        for voice in voices {
            defaultVoicePopup.addItem(withTitle: voice.displayName == voice.id ? voice.id : "\(voice.displayName) [\(voice.id)]")
            defaultVoicePopup.lastItem?.representedObject = voice.id
        }
        let current = settings.defaultVoiceID
        if !ids.contains(current) {
            defaultVoicePopup.addItem(withTitle: "\(current) (not installed)")
            defaultVoicePopup.lastItem?.representedObject = current
            ids.append(current)
        }
        if let item = defaultVoicePopup.itemArray.first(where: { ($0.representedObject as? String) == current }) {
            defaultVoicePopup.select(item)
        }
    }

    private func updateInboxStatus(active: Bool, error: String?) {
        if let error {
            inboxStatusLabel.stringValue = "Error: \(error)"
            inboxStatusLabel.textColor = .systemRed
        } else if active {
            inboxStatusLabel.stringValue = "Status: Active, watching \(settings.backgroundInboxURL.path)"
            inboxStatusLabel.textColor = .systemGreen
        } else {
            inboxStatusLabel.stringValue = "Status: Off"
            inboxStatusLabel.textColor = .secondaryLabelColor
        }
        inboxStatusLabel.setAccessibilityLabel(inboxStatusLabel.stringValue)
    }

    /// Pulls every control's value from `AppSettings`.
    public func reloadFromSettings() {
        isReloading = true
        defer { isReloading = false }
        rebuildVoicePopup(coordinator.availableVoices)
        defaultSpeedSlider.doubleValue = settings.defaultSpeed
        defaultSpeedLabel.stringValue = String(format: "%.2f×", settings.defaultSpeed)
        highlightCheckbox.state = settings.highlightReadingPosition ? .on : .off
        autoResumeCheckbox.state = settings.autoResumeOnOutputChange ? .on : .off

        modelsFolderLabel.stringValue = settings.effectiveModelsDirectory.path
        useDefaultModelsFolderButton.isEnabled = settings.customModelsDirectory?.isEmpty == false
        let linked = settings.linkedModelPaths.count
        linkedModelsCountLabel.stringValue = linked == 1 ? "1 linked external model" : "\(linked) linked external models"

        inboxEnabledCheckbox.state = settings.backgroundInputEnabled ? .on : .off
        if inboxPathField.currentEditor() == nil { inboxPathField.stringValue = settings.backgroundInboxPath }
        if let item = queueModePopup.itemArray.first(where: { ($0.representedObject as? String) == settings.backgroundQueueMode.rawValue }) {
            queueModePopup.select(item)
        }
        autoDeleteCheckbox.state = settings.backgroundAutoDeleteProcessed ? .on : .off
        for control in [inboxPathField, chooseInboxButton, queueModePopup, autoDeleteCheckbox] as [NSControl] {
            control.isEnabled = settings.backgroundInputEnabled
        }
        updateInboxStatus(active: services.isInboxActive, error: services.inboxErrorMessage)

        bloopEnabledCheckbox.state = settings.statusBloopEnabled ? .on : .off
        bloopIntervalSlider.doubleValue = settings.statusBloopIntervalSeconds
        bloopIntervalLabel.stringValue = String(format: "%.1f s", settings.statusBloopIntervalSeconds)
        bloopVolumeSlider.doubleValue = settings.statusBloopVolume
        bloopVolumeLabel.stringValue = "\(Int((settings.statusBloopVolume * 100).rounded()))%"
        for control in [bloopIntervalSlider, bloopVolumeSlider, testBloopButton] as [NSControl] {
            control.isEnabled = settings.statusBloopEnabled
        }
    }

    // MARK: Actions

    @objc private func defaultVoiceChanged() {
        if let id = defaultVoicePopup.selectedItem?.representedObject as? String { settings.defaultVoiceID = id }
    }

    @objc private func defaultSpeedChanged() {
        settings.defaultSpeed = (defaultSpeedSlider.doubleValue * 20).rounded() / 20
        defaultSpeedLabel.stringValue = String(format: "%.2f×", settings.defaultSpeed)
    }

    @objc private func highlightChanged() { settings.highlightReadingPosition = highlightCheckbox.state == .on }
    @objc private func autoResumeChanged() { settings.autoResumeOnOutputChange = autoResumeCheckbox.state == .on }

    @objc public func applyDefaultsNow() {
        services.applyDefaultsToCoordinator()
        if coordinator !== services.coordinator {
            coordinator.selectedEngineID = settings.defaultEngineID
            if coordinator.availableVoices.contains(where: { $0.id == settings.defaultVoiceID }) {
                coordinator.selectedVoiceID = settings.defaultVoiceID
            }
            coordinator.speed = settings.defaultSpeed
            coordinator.autoResumeOnOutputChange = settings.autoResumeOnOutputChange
        }
        UI.announce("Defaults applied", from: window)
    }

    private func chooseFolder(message: String, completion: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    @objc private func chooseModelsFolder() {
        chooseFolder(message: "Choose a folder outside LocalTTS.app for voice models.") { [weak self] url in
            self?.setModelsFolder(url)
        }
    }

    /// Sets a custom managed models folder. Folders inside an `.app` bundle are refused.
    public func setModelsFolder(_ url: URL) {
        guard !LocalModelImporter.isInsideAppBundle(url) else {
            modelsFolderLabel.stringValue = "Choose a folder outside any .app bundle."
            return
        }
        settings.customModelsDirectory = url.path
        syncModelStorage()
    }

    @objc public func useDefaultModelsFolder() {
        settings.customModelsDirectory = nil
        syncModelStorage()
    }

    private func syncModelStorage() {
        reloadFromSettings()
    }

    private func syncInbox() {
        reloadFromSettings()
    }
    @objc private func revealModelsFolder() { UI.revealInFinder(settings.effectiveModelsDirectory) }
    @objc private func manageVoices() { onManageVoices?(.localFiles) }

    @objc private func inboxEnabledChanged() {
        settings.backgroundInputEnabled = inboxEnabledCheckbox.state == .on
        syncInbox()
    }

    @objc private func inboxPathCommitted() { commitInboxPath(inboxPathField.stringValue) }

    public func controlTextDidEndEditing(_ notification: Notification) {
        if (notification.object as? NSTextField) === inboxPathField { commitInboxPath(inboxPathField.stringValue) }
    }

    public func commitInboxPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isReloading, !trimmed.isEmpty, trimmed != settings.backgroundInboxPath else { return }
        settings.backgroundInboxPath = trimmed
        syncInbox()
    }

    @objc private func chooseInboxFolder() {
        chooseFolder(message: "Choose the local folder agents will write deliberate commands into.") { [weak self] url in
            self?.commitInboxPath(url.path)
        }
    }

    @objc private func revealInbox() { UI.revealInFinder(settings.backgroundInboxURL) }

    @objc private func queueModeChanged() {
        if let raw = queueModePopup.selectedItem?.representedObject as? String, let mode = BackgroundQueueMode(rawValue: raw) {
            settings.backgroundQueueMode = mode
        }
    }

    @objc private func autoDeleteChanged() {
        settings.backgroundAutoDeleteProcessed = autoDeleteCheckbox.state == .on
        syncInbox()
    }
    @objc private func copyCLIUsage() { UI.copyToPasteboard(Self.cliUsageExample) }

    @objc private func bloopEnabledChanged() {
        settings.statusBloopEnabled = bloopEnabledCheckbox.state == .on
        reloadFromSettings()
    }

    @objc private func bloopIntervalChanged() {
        settings.statusBloopIntervalSeconds = (bloopIntervalSlider.doubleValue * 10).rounded() / 10
        bloopIntervalLabel.stringValue = String(format: "%.1f s", settings.statusBloopIntervalSeconds)
    }

    @objc private func bloopVolumeChanged() {
        settings.statusBloopVolume = (bloopVolumeSlider.doubleValue * 100).rounded() / 100
        bloopVolumeLabel.stringValue = "\(Int((settings.statusBloopVolume * 100).rounded()))%"
    }

    @objc public func testBloop() { services.previewStatusBloop() }
    @objc public func stopBloop() { services.stopThinkingSignal() }
    @objc private func showGuide() { onShowGuide?() }
    @objc private func setUpVoice() { onSetUpVoice?() }

    @objc private func confirmReset() {
        guard let window, window.isVisible else {
            resetToDefaults()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Reset all settings to their defaults?"
        alert.informativeText = "Playback defaults, model storage, linked models, background input (turned off), and bloop "
            + "preferences are reset. Installed voice files are not deleted."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.resetToDefaults() }
        }
    }

    /// Restores every setting to its default (background input off) and refreshes the controls.
    public func resetToDefaults() {
        settings.resetToDefaults()
        reloadFromSettings()
        UI.announce("Settings reset to defaults", from: window)
    }
}
