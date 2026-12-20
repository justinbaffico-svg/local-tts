import AppKit
import Combine
import LocalTTSCore

@MainActor
public final class MainWindowController: NSWindowController, NSTextViewDelegate, NSMenuItemValidation {
    public let coordinator: PlaybackCoordinator
    private let editor = PlainTextView()
    public var textView: NSTextView { editor }
    public let playButton = NSButton()
    public let stopButton = NSButton()
    public let clearButton = NSButton()
    public let speedSlider = NSSlider(value: 1, minValue: 0.5, maxValue: 2, target: nil, action: nil)
    public let voicePopup = NSPopUpButton()
    public let enginePopup = NSPopUpButton()

    private let speedValueLabel = NSTextField(labelWithString: "1.00×")
    private let placeholder = NSTextField(labelWithString: "Paste or type text here, then press Play (⌘↩)")
    private let countLabel = NSTextField(labelWithString: "")
    private let statusDot = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let outputDeviceLabel = NSTextField(labelWithString: "")
    private let metricsLabel = NSTextField(labelWithString: "")
    private var subscriptions: Set<AnyCancellable> = []

    public init(coordinator: PlaybackCoordinator = PlaybackCoordinator()) {
        self.coordinator = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 380),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Local TTS"
        window.contentMinSize = NSSize(width: 480, height: 300)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("LocalTTSMainWindow")
        makeContent(in: window)
        bindCoordinator()
        focusTextEditor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(coordinator:)") }

    private func makeContent(in window: NSWindow) {
        let engineLabel = NSTextField(labelWithString: "Engine:")
        let voiceLabel = NSTextField(labelWithString: "Voice:")
        let speedLabel = NSTextField(labelWithString: "Speed:")
        enginePopup.setAccessibilityIdentifier("enginePicker")
        enginePopup.setAccessibilityLabel("TTS Engine")
        voicePopup.setAccessibilityIdentifier("voicePicker")
        voicePopup.setAccessibilityLabel("Voice Model")
        speedSlider.setAccessibilityIdentifier("speedSlider")
        speedSlider.setAccessibilityLabel("Speech Speed")
        speedValueLabel.setAccessibilityIdentifier("speedValueLabel")
        speedSlider.isContinuous = true
        speedValueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        voicePopup.target = self
        voicePopup.action = #selector(voiceChanged)
        speedSlider.target = self
        speedSlider.action = #selector(speedChanged)
        let controls = row([engineLabel, enginePopup, voiceLabel, voicePopup, speedLabel, speedSlider, speedValueLabel])
        enginePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        voicePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        speedSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true
        speedSlider.widthAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true
        speedValueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true

        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 10, height: 10)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityIdentifier("ttsTextEditor")
        editor.setAccessibilityLabel("Text to speak")
        editor.delegate = self
        editor.onTextSet = { [weak self] in self?.updateTextControls() }
        editor.onEscape = { [weak self] in
            guard let self, isActive else { return false }
            stopPlayback()
            return true
        }

        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        let editorArea = NSView()
        editorArea.addSubview(scroll)
        editorArea.addSubview(placeholder)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        placeholder.font = .systemFont(ofSize: 14)
        placeholder.textColor = .placeholderTextColor
        placeholder.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: editorArea.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: editorArea.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: editorArea.bottomAnchor),
            placeholder.leadingAnchor.constraint(equalTo: editorArea.leadingAnchor, constant: 16),
            placeholder.topAnchor.constraint(equalTo: editorArea.topAnchor, constant: 11),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: editorArea.trailingAnchor, constant: -12),
        ])

        configure(playButton, title: "Play", symbol: "play.fill", action: #selector(playCurrentText), id: "playButton")
        playButton.bezelColor = .controlAccentColor
        configure(stopButton, title: "Stop", symbol: "stop.fill", action: #selector(stopPlayback), id: "stopButton")
        configure(clearButton, title: "Clear", symbol: nil, action: #selector(clearText), id: "clearButton")
        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        countLabel.alignment = .right
        let actions = row([playButton, stopButton, clearButton, NSView(), countLabel])

        statusDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))
        statusDot.setAccessibilityElement(false)
        statusLabel.setAccessibilityIdentifier("statusLabel")
        outputDeviceLabel.setAccessibilityIdentifier("outputDeviceLabel")
        let offline = NSTextField(labelWithString: "100% Offline")
        for label in [statusLabel, outputDeviceLabel, metricsLabel, offline] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.lineBreakMode = .byTruncatingTail
        }
        outputDeviceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        offline.textColor = .secondaryLabelColor
        let status = row([statusDot, statusLabel, NSView(), outputDeviceLabel, metricsLabel, offline])

        let content = NSView()
        window.contentView = content
        let stack = NSStackView(views: [controls, editorArea, actions, NSBox.separator(), status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func configure(_ button: NSButton, title: String, symbol: String?, action: Selector, id: String) {
        button.title = title
        button.target = self
        button.action = action
        button.bezelStyle = .push
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
        }
        button.setAccessibilityIdentifier(id)
        button.setAccessibilityLabel(title)
    }

    private func bindCoordinator() {
        coordinator.$availableEngines.sink { [weak self] engines in
            guard let self else { return }
            enginePopup.removeAllItems()
            for engine in engines {
                enginePopup.addItem(withTitle: engine.displayName)
                enginePopup.lastItem?.representedObject = engine.id
                enginePopup.lastItem?.toolTip = engine.statusNote
            }
            select(coordinator.selectedEngineID, in: enginePopup)
            updateTextControls(engines: engines)
        }.store(in: &subscriptions)
        coordinator.$availableVoices.sink { [weak self] voices in
            guard let self else { return }
            voicePopup.removeAllItems()
            for voice in voices {
                let title = voicePopup.item(withTitle: voice.displayName) == nil ? voice.displayName : "\(voice.displayName) [\(voice.id)]"
                voicePopup.addItem(withTitle: title)
                voicePopup.lastItem?.representedObject = voice.id
                voicePopup.lastItem?.toolTip = voice.licenseSummary
            }
            voicePopup.isEnabled = !voices.isEmpty
            select(coordinator.selectedVoiceID, in: voicePopup)
        }.store(in: &subscriptions)
        coordinator.$selectedEngineID.sink { [weak self] id in
            guard let self else { return }
            select(id, in: enginePopup)
            updateTextControls(engineID: id)
        }.store(in: &subscriptions)
        coordinator.$selectedVoiceID.sink { [weak self] id in
            guard let self else { return }
            select(id, in: voicePopup)
        }.store(in: &subscriptions)
        coordinator.$speed.sink { [weak self] speed in
            let displaySpeed = speed.isNaN ? 1 : min(max(speed, 0.5), 2)
            self?.speedSlider.doubleValue = displaySpeed
            self?.speedValueLabel.stringValue = String(format: "%.2f×", displaySpeed)
        }.store(in: &subscriptions)
        coordinator.$state.sink { [weak self] state in self?.updateStatus(state) }.store(in: &subscriptions)
        coordinator.$outputDeviceName.sink { [weak self] name in
            self?.outputDeviceLabel.stringValue = "Output: \(name)"
            self?.outputDeviceLabel.toolTip = name
        }.store(in: &subscriptions)
        coordinator.$lastMetrics.sink { [weak self] metrics in
            self?.metricsLabel.isHidden = metrics == nil
            self?.metricsLabel.stringValue = metrics.map { String(format: "TTFA: %.0f ms", $0.timeToFirstAudioMs) } ?? ""
            self?.metricsLabel.toolTip = metrics == nil
                ? nil
                : "Time to first scheduled audio (excluding downstream Bluetooth codec latency)"
        }.store(in: &subscriptions)
    }

    private func select(_ id: String, in popup: NSPopUpButton) {
        if let item = popup.itemArray.first(where: { ($0.representedObject as? String) == id }) { popup.select(item) }
    }

    private func updateTextControls(engineID: String? = nil, engines: [TTSEngineDescriptor]? = nil) {
        let text = textView.string
        let selected = engineID ?? coordinator.selectedEngineID
        playButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (engines ?? coordinator.availableEngines).contains { $0.id == selected && $0.isAvailable }
        clearButton.isEnabled = !text.isEmpty
        placeholder.isHidden = !text.isEmpty
        countLabel.stringValue = "\(text.split(whereSeparator: \.isWhitespace).count) words  ·  \(text.count) characters"
    }

    private func updateStatus(_ state: PlaybackCoordinator.State) {
        let color: NSColor
        let text: String
        switch state {
        case .idle: (text, color) = ("Ready", .secondaryLabelColor)
        case .synthesizing: (text, color) = ("Synthesizing…", .systemOrange)
        case .playing: (text, color) = ("Playing", .systemGreen)
        case .stopped: (text, color) = ("Stopped", .secondaryLabelColor)
        case .error(let message): (text, color) = (message, .systemRed)
        }
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        statusDot.contentTintColor = color
        stopButton.isEnabled = state == .synthesizing || state == .playing
    }

    private var isActive: Bool { coordinator.state == .synthesizing || coordinator.state == .playing }

    public func textDidChange(_ notification: Notification) { updateTextControls() }
    public func focusTextEditor() { window?.makeFirstResponder(editor) }

    @objc public func playCurrentText() { coordinator.speak(textView.string) }
    @objc public func stopPlayback() { coordinator.stop() }
    @objc public func clearText() {
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        focusTextEditor()
    }

    @objc public func reloadVoices() { coordinator.refreshEnginesAndVoices() }
    @objc private func engineChanged() {
        if let id = enginePopup.selectedItem?.representedObject as? String { coordinator.selectedEngineID = id }
    }
    @objc private func voiceChanged() {
        if let id = voicePopup.selectedItem?.representedObject as? String { coordinator.selectedVoiceID = id }
    }
    @objc private func speedChanged() { coordinator.speed = speedSlider.doubleValue }

    public override func cancelOperation(_ sender: Any?) {
        if isActive { stopPlayback() } else { super.cancelOperation(sender) }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(playCurrentText): playButton.isEnabled
        case #selector(stopPlayback): stopButton.isEnabled
        case #selector(clearText): clearButton.isEnabled
        default: true
        }
    }
}

private final class PlainTextView: NSTextView {
    var onTextSet: (() -> Void)?
    var onEscape: (() -> Bool)?

    override var string: String {
        didSet { onTextSet?() }
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if let plain = pasteboard.string(forType: .string) {
            insertText(plain, replacementRange: selectedRange())
        } else if let data = pasteboard.data(forType: .rtf),
                  let text = NSAttributedString(rtf: data, documentAttributes: nil)?.string {
            insertText(text, replacementRange: selectedRange())
        } else {
            pasteAsPlainText(sender)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if onEscape?() != true { super.cancelOperation(sender) }
    }
}

private extension NSBox {
    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}
