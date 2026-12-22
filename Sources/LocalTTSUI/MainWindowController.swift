import AppKit
import Combine
import LocalTTSCore
import UniformTypeIdentifiers

/// The consumer-first main window: a plain-text editor with transport controls, live speed, reading-position
/// highlighting, inline setup / error banners, and a status bar. Everything runs on this Mac.
@MainActor
public final class MainWindowController: NSWindowController, NSTextViewDelegate, NSMenuItemValidation, NSWindowDelegate {
    public let services: LocalTTSServices
    public let coordinator: PlaybackCoordinator
    public var settings: AppSettings { services.settings }

    /// File extensions accepted by Open… and drag-and-drop.
    public static let supportedTextExtensions: Set<String> = ["txt", "text", "md", "markdown", "rtf"]
    public static let speedStep = 0.1

    private let editor = PlainTextView(usingTextLayoutManager: false)
    public var textView: NSTextView { editor }

    // Top control bar
    public let enginePopup = NSPopUpButton()
    public let voicePopup = NSPopUpButton()
    public let voicesButton = NSButton()
    public let speedSlider = NSSlider(value: 1, minValue: 0.5, maxValue: 2, target: nil, action: nil)
    public let speedValueLabel = NSTextField(labelWithString: "1.00×")
    public let settingsButton = NSButton()
    public let guideButton = NSButton()

    // Transport row
    public let playButton = NSButton()
    public let pauseResumeButton = NSButton()
    public let stopButton = NSButton()
    public let clearButton = NSButton()
    public let openFileButton = NSButton()
    public let countLabel = NSTextField(labelWithString: "")

    // Banners
    public let agentGuideBanner = NSBox()
    public let dismissGuideButton = NSButton()
    public let noModelBanner = NSBox()
    public let noModelSetupButton = NSButton()
    public let errorBanner = NSBox()
    public let errorTitleLabel = NSTextField(labelWithString: "")
    public let errorMessageLabel = NSTextField(wrappingLabelWithString: "")
    public let errorActionButton = NSButton()
    public let errorDismissButton = NSButton()

    // Status bar
    public let statusLabel = NSTextField(labelWithString: "")
    public let outputDeviceLabel = NSTextField(labelWithString: "")
    public let inboxStatusBadge = NSTextField(labelWithString: "Inbox On")
    public let thinkingBadge = NSButton()
    public let metricsLabel = NSTextField(labelWithString: "")
    public let privacyBadge = NSTextField(labelWithString: "Offline · No Mic")

    private let statusDot = NSImageView()
    private let placeholder = NSTextField(labelWithString: "Paste or type text here, or open a file, then press Play (⌘↩)")

    /// The most recent VoiceOver announcement posted by this window (exposed for tests and diagnostics).
    public private(set) var lastAnnouncement: String?
    /// The range currently carrying the reading-position highlight, if any.
    public private(set) var currentHighlightRange: NSRange?
    /// The error shown in the inline banner (nil when hidden or dismissed).
    public private(set) var displayedError: ActionableError?

    private var subscriptions: Set<AnyCancellable> = []
    private var previousState: PlaybackCoordinator.State = .idle
    private var previousStatusDetail: String?
    private var lastHighlightRequest: NSRange?
    private var highlightEnabled = true
    private var wrapperSuiteName: String?

    private var onboardingStorage: OnboardingWindowController?
    private var voicesStorage: VoiceCatalogWindowController?
    private var settingsStorage: SettingsWindowController?

    // MARK: Init

    public convenience init(services: LocalTTSServices = LocalTTSServices()) {
        self.init(services: services, coordinator: services.coordinator, wrapperSuiteName: nil)
    }

    /// Backward-compatible entry point: drives the exact `coordinator` passed in. A lightweight, isolated
    /// `LocalTTSServices` (its own throwaway preferences suite, no dev-workspace models, silent bloop) backs the
    /// secondary windows, so this never reads or writes the user's real preferences.
    public convenience init(coordinator: PlaybackCoordinator) {
        let suite = "LocalTTS.CoordinatorWrapper.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let wrapper = LocalTTSServices(
            userDefaults: defaults,
            includeDevWorkspaceFallback: false,
            playsBloopAudio: false
        )
        // The wrapper's own coordinator is never used for speech; stop its device monitor right away.
        wrapper.coordinator.shutdown()
        self.init(services: wrapper, coordinator: coordinator, wrapperSuiteName: suite)
    }

    private init(services: LocalTTSServices, coordinator: PlaybackCoordinator, wrapperSuiteName: String?) {
        self.services = services
        self.coordinator = coordinator
        self.wrapperSuiteName = wrapperSuiteName
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Local TTS"
        window.contentMinSize = NSSize(width: 540, height: 380)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("LocalTTSMainWindow")
        window.delegate = self
        window.setAccessibilityIdentifier("mainWindow")
        makeContent(in: window)
        configureKeyViewLoop(in: window)
        bindCoordinator()
        bindServices()
        focusTextEditor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(services:) or init(coordinator:)") }

    // MARK: Layout

    private func makeContent(in window: NSWindow) {
        let controls = makeControlBar()
        let editorArea = makeEditorArea()
        makeGuideBanner()
        makeNoModelBanner()
        makeErrorBanner()
        let actions = makeTransportRow()
        let status = makeStatusBar()

        let content = NSView()
        window.contentView = content
        let separator = NSBox()
        separator.boxType = .separator
        let stack = NSStackView(views: [agentGuideBanner, noModelBanner, controls, editorArea, errorBanner, actions, separator, status])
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
            editorArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if view !== editorArea { view.setContentHuggingPriority(.init(751), for: .vertical) }
        }
        editorArea.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    private func makeControlBar() -> NSStackView {
        let engineLabel = NSTextField(labelWithString: "Engine:")
        let voiceLabel = NSTextField(labelWithString: "Voice:")
        let speedLabel = NSTextField(labelWithString: "Speed:")
        UI.identify(enginePopup, id: "enginePicker", label: "TTS Engine", help: "Choose the local speech engine.")
        UI.identify(voicePopup, id: "voicePicker", label: "Voice Model", help: "Choose an installed voice model.")
        UI.identify(speedSlider, id: "speedSlider", label: "Speech Speed",
                    help: "Adjust speed live without restarting (⌘+ faster, ⌘- slower, ⌘0 reset).")
        speedValueLabel.setAccessibilityIdentifier("speedValueLabel")
        speedValueLabel.setAccessibilityLabel("Current speed")
        speedSlider.isContinuous = true
        speedValueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        voicePopup.target = self
        voicePopup.action = #selector(voiceChanged)
        speedSlider.target = self
        speedSlider.action = #selector(speedChanged)
        UI.configure(voicesButton, title: "Voices…", id: "voicesButton", label: "Manage Voices and Models",
                     help: "Download, link, or import voice models (⇧⌘V).", target: self, action: #selector(openVoicesWindow))
        UI.configure(settingsButton, title: "Settings…", id: "settingsButton", label: "Settings",
                     help: "Playback defaults, model storage, optional agent inbox (⌘,).", target: self,
                     action: #selector(openSettingsWindow))
        guideButton.bezelStyle = .helpButton
        guideButton.title = ""
        UI.identify(guideButton, id: "guideButton", label: "Quick Guide", help: "Show or hide the Quick Guide (⇧⌘?).")
        guideButton.target = self
        guideButton.action = #selector(toggleAgentGuide)

        let controls = UI.hstack([engineLabel, enginePopup, voiceLabel, voicePopup, voicesButton,
                                  speedLabel, speedSlider, speedValueLabel, settingsButton, guideButton])
        enginePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        voicePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        speedSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        speedSlider.widthAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true
        speedValueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        return controls
    }

    private func makeEditorArea() -> NSView {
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
        editor.setAccessibilityHelp("Paste (⌘V), type, open (⌘O), or drop a .txt, .md, or .rtf file. Press ⌘↩ to play.")
        editor.delegate = self
        editor.onTextSet = { [weak self] in
            self?.clearHighlight()
            self?.updateTextControls()
        }
        editor.onEscape = { [weak self] in
            guard let self, isActive else { return false }
            stopPlayback()
            return true
        }
        editor.onFileDrop = { [weak self] url in
            guard let self else { return false }
            do {
                try loadTextFile(at: url)
                return true
            } catch {
                presentFileError(error)
                return false
            }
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
        return editorArea
    }

    private func makeGuideBanner() {
        let title = UI.label("Quick Guide", font: .boldSystemFont(ofSize: NSFont.systemFontSize))
        let lines = [
            "1. Paste (⌘V) or open text (⌘O), then press Play (⌘↩).",
            "2. Pause/Resume (⇧⌘P), adjust Speed live (⌘+ / ⌘- / ⌘0), skip sentences (⌥⌘← / ⌥⌘→), or Stop (⌘. or Esc).",
            "3. Offline and no mic (100% local). No screen reading or OCR. Optional agent inbox in Settings… (⌘,); models in Voices… (⇧⌘V).",
        ].map { UI.wrapping($0, font: .systemFont(ofSize: NSFont.smallSystemFontSize)) }
        UI.configure(dismissGuideButton, title: "Hide Guide", id: "dismissGuideButton", label: "Hide Quick Guide",
                     help: "Hide this guide. Reopen it anytime with ? or Help → Local TTS Quick Guide.",
                     target: self, action: #selector(dismissAgentGuide))
        dismissGuideButton.controlSize = .small
        let header = UI.hstack([title, UI.spacer(), dismissGuideButton])
        let body = UI.vstack([header] + lines, spacing: 4)
        UI.makeBanner(agentGuideBanner, content: body, tint: .controlAccentColor, id: "agentGuideBanner", label: "Quick Guide")
        for line in lines { line.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        header.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
    }

    private func makeNoModelBanner() {
        let icon = UI.symbol("exclamationmark.circle.fill", color: .systemOrange)
        let text = UI.wrapping(ModelDisclosureCopy.noModelBannerText)
        text.setAccessibilityIdentifier("noModelBannerText")
        UI.configure(noModelSetupButton, title: "Set Up Voice…", id: "noModelSetupButton", label: "Set Up Voice",
                     help: "Download a curated voice, link an existing local model, or paste a Hugging Face link.",
                     target: self, action: #selector(openOnboardingWindow))
        noModelSetupButton.bezelColor = .controlAccentColor
        noModelSetupButton.keyEquivalent = ""
        let row = UI.hstack([icon, text, noModelSetupButton])
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        UI.makeBanner(noModelBanner, content: row, tint: .systemOrange, id: "noModelBanner", label: "No voice model installed")
    }

    private func makeErrorBanner() {
        let icon = UI.symbol("exclamationmark.triangle.fill", color: .systemRed)
        errorTitleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        errorTitleLabel.setAccessibilityIdentifier("errorTitleLabel")
        errorMessageLabel.setAccessibilityIdentifier("errorMessageLabel")
        errorMessageLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let text = UI.vstack([errorTitleLabel, errorMessageLabel], spacing: 2)
        errorMessageLabel.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        UI.configure(errorActionButton, title: "Fix…", id: "errorActionButton", label: "Fix the problem",
                     help: "Run the suggested recovery action.", target: self, action: #selector(performErrorAction))
        UI.configure(errorDismissButton, title: "Dismiss", id: "errorDismissButton", label: "Dismiss error",
                     help: "Hide this message.", target: self, action: #selector(dismissError))
        let row = UI.hstack([icon, text, errorActionButton, errorDismissButton])
        UI.makeBanner(errorBanner, content: row, tint: .systemRed, id: "errorBanner", label: "Playback problem")
        errorBanner.isHidden = true
    }

    private func makeTransportRow() -> NSStackView {
        UI.configure(playButton, title: "Play", symbol: "play.fill", id: "playButton", label: "Play",
                     help: "Speak the text (⌘↩).", target: self, action: #selector(playCurrentText))
        playButton.bezelColor = .controlAccentColor
        UI.configure(pauseResumeButton, title: "Pause", symbol: "pause.fill", id: "pauseResumeButton", label: "Pause",
                     help: "Pause or resume speech (⇧⌘P).", target: self, action: #selector(pauseOrResume))
        UI.configure(stopButton, title: "Stop", symbol: "stop.fill", id: "stopButton", label: "Stop",
                     help: "Stop speech (⌘. or Esc).", target: self, action: #selector(stopPlayback))
        UI.configure(clearButton, title: "Clear", id: "clearButton", label: "Clear",
                     help: "Clear the editor (⌘K).", target: self, action: #selector(clearText))
        UI.configure(openFileButton, title: "Open…", symbol: "doc", id: "openFileButton", label: "Open Text File",
                     help: "Open a .txt, .md, or .rtf file as plain text (⌘O).", target: self, action: #selector(openTextFile))
        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        countLabel.alignment = .right
        countLabel.setAccessibilityIdentifier("countLabel")
        countLabel.lineBreakMode = .byTruncatingHead
        countLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return UI.hstack([playButton, pauseResumeButton, stopButton, clearButton, openFileButton, UI.spacer(), countLabel])
    }

    private func makeStatusBar() -> NSStackView {
        statusDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))
        statusDot.setAccessibilityElement(false)
        statusLabel.setAccessibilityIdentifier("statusLabel")
        statusLabel.setAccessibilityLabel("Playback status")
        outputDeviceLabel.setAccessibilityIdentifier("outputDeviceLabel")
        metricsLabel.setAccessibilityIdentifier("metricsLabel")
        inboxStatusBadge.setAccessibilityIdentifier("inboxStatusBadge")
        inboxStatusBadge.toolTip = "The opt-in background inbox is watching its local folder for deliberate commands."
        inboxStatusBadge.textColor = .systemBlue
        privacyBadge.setAccessibilityIdentifier("privacyBadge")
        privacyBadge.toolTip = "Speech is generated on this Mac. LocalTTS never uses the microphone, never reads your screen, "
            + "and only goes online when you explicitly download a voice, inspect a link, or play an online sample."
        privacyBadge.textColor = .secondaryLabelColor

        thinkingBadge.title = "Thinking…"
        thinkingBadge.bezelStyle = .inline
        thinkingBadge.controlSize = .small
        thinkingBadge.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        thinkingBadge.imagePosition = .imageLeading
        UI.identify(thinkingBadge, id: "thinkingBadge", label: "Thinking signal active. Click to silence.",
                    help: "An agent sent a thinking signal. Click to stop the status bloop now.")
        thinkingBadge.target = self
        thinkingBadge.action = #selector(silenceThinkingSignal)

        for label in [statusLabel, outputDeviceLabel, metricsLabel, privacyBadge, inboxStatusBadge] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.lineBreakMode = .byTruncatingTail
        }
        outputDeviceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        return UI.hstack([statusDot, statusLabel, UI.spacer(), outputDeviceLabel, inboxStatusBadge,
                          thinkingBadge, metricsLabel, privacyBadge])
    }

    /// The explicit Tab order for the main window. Hidden controls are skipped automatically by AppKit.
    public var keyViewOrder: [NSView] {
        [dismissGuideButton, noModelSetupButton, enginePopup, voicePopup, voicesButton, speedSlider, settingsButton,
         guideButton, editor, errorActionButton, errorDismissButton, playButton, pauseResumeButton, stopButton,
         clearButton, openFileButton, thinkingBadge]
    }

    private func configureKeyViewLoop(in window: NSWindow) {
        window.autorecalculatesKeyViewLoop = false
        let order = keyViewOrder
        for (index, view) in order.enumerated() {
            view.nextKeyView = order[(index + 1) % order.count]
        }
        window.initialFirstResponder = editor
    }

    // MARK: Bindings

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
            if voices.isEmpty {
                voicePopup.addItem(withTitle: "No voice installed")
                voicePopup.lastItem?.isEnabled = false
            }
            voicePopup.isEnabled = !voices.isEmpty
            select(coordinator.selectedVoiceID, in: voicePopup)
            noModelBanner.isHidden = !voices.isEmpty
        }.store(in: &subscriptions)
        coordinator.$selectedEngineID.sink { [weak self] id in
            guard let self else { return }
            select(id, in: enginePopup)
            updateTextControls(engineID: id)
        }.store(in: &subscriptions)
        coordinator.$selectedVoiceID.sink { [weak self] id in
            self?.select(id, in: self?.voicePopup)
        }.store(in: &subscriptions)
        coordinator.$speed.sink { [weak self] speed in
            let displaySpeed = speed.isNaN ? 1 : min(max(speed, 0.5), 2)
            self?.speedSlider.doubleValue = displaySpeed
            self?.speedValueLabel.stringValue = String(format: "%.2f×", displaySpeed)
            self?.speedSlider.setAccessibilityValueDescription(String(format: "%.2f times", displaySpeed))
        }.store(in: &subscriptions)
        Publishers.CombineLatest(coordinator.$state, coordinator.$statusDetail)
            .sink { [weak self] state, detail in self?.updateStatus(state, detail: detail) }
            .store(in: &subscriptions)
        Publishers.CombineLatest3(coordinator.$state, coordinator.$activeSegmentIndex, coordinator.$totalSegmentCount)
            .sink { [weak self] state, index, total in self?.updateCountLabel(state: state, segmentIndex: index, total: total) }
            .store(in: &subscriptions)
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
        coordinator.$lastError.sink { [weak self] error in
            self?.showError(error)
        }.store(in: &subscriptions)
        Publishers.CombineLatest(coordinator.$activeHighlightRange, settings.$highlightReadingPosition)
            .sink { [weak self] range, enabled in self?.applyHighlight(range: range, enabled: enabled) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                             object: NSWorkspace.shared)
            .sink { [weak self] _ in
                guard let self else { return }
                applyHighlight(range: lastHighlightRequest, enabled: highlightEnabled)
            }
            .store(in: &subscriptions)
    }

    private func bindServices() {
        settings.$hasDismissedAgentGuide.sink { [weak self] dismissed in
            self?.agentGuideBanner.isHidden = dismissed
        }.store(in: &subscriptions)
        services.$isInboxActive.sink { [weak self] active in
            self?.inboxStatusBadge.isHidden = !active
        }.store(in: &subscriptions)
        services.$isThinkingSignalActive.sink { [weak self] active in
            self?.thinkingBadge.isHidden = !active
        }.store(in: &subscriptions)
        if coordinator !== services.coordinator {
            // Legacy mode: keep the injected coordinator's voice list in sync with downloads/imports/removals.
            services.voiceManager.$states.dropFirst().sink { [weak self] _ in
                DispatchQueue.main.async { self?.coordinator.refreshEnginesAndVoices() }
            }.store(in: &subscriptions)
        }
    }

    private func select(_ id: String, in popup: NSPopUpButton?) {
        guard let popup else { return }
        if let item = popup.itemArray.first(where: { ($0.representedObject as? String) == id }) { popup.select(item) }
    }

    // MARK: State presentation

    private func updateTextControls(engineID: String? = nil, engines: [TTSEngineDescriptor]? = nil) {
        let text = textView.string
        let selected = engineID ?? coordinator.selectedEngineID
        playButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (engines ?? coordinator.availableEngines).contains { $0.id == selected && $0.isAvailable }
        clearButton.isEnabled = !text.isEmpty
        placeholder.isHidden = !text.isEmpty
        updateCountLabel(state: coordinator.state, segmentIndex: coordinator.activeSegmentIndex,
                         total: coordinator.totalSegmentCount)
    }

    private func updateCountLabel(state: PlaybackCoordinator.State, segmentIndex: Int?, total: Int) {
        let text = textView.string
        let words = text.split(whereSeparator: \.isWhitespace).count
        let speaking = state == .synthesizing || state == .playing || state == .paused
        if speaking, let segmentIndex, total > 0 {
            countLabel.stringValue = "Segment \(segmentIndex + 1)/\(total) · \(words) words"
        } else {
            countLabel.stringValue = "\(words) words · \(text.count) characters"
        }
        countLabel.setAccessibilityLabel(countLabel.stringValue)
    }

    private func updateStatus(_ state: PlaybackCoordinator.State, detail: String?) {
        let color: NSColor
        var text: String
        switch state {
        case .idle: (text, color) = ("Ready", .secondaryLabelColor)
        case .synthesizing: (text, color) = ("Synthesizing…", .systemOrange)
        case .playing: (text, color) = ("Playing", .systemGreen)
        case .paused: (text, color) = ("Paused", .systemYellow)
        case .stopped: (text, color) = ("Stopped", .secondaryLabelColor)
        case .error(let message): (text, color) = (message, .systemRed)
        }
        if let detail, !detail.isEmpty { text += " · \(detail)" }
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        statusLabel.setAccessibilityValue(text)
        statusDot.contentTintColor = color

        let active = state == .synthesizing || state == .playing || state == .paused
        stopButton.isEnabled = active
        let paused = state == .paused
        pauseResumeButton.title = paused ? "Resume" : "Pause"
        pauseResumeButton.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        pauseResumeButton.setAccessibilityLabel(paused ? "Resume" : "Pause")
        pauseResumeButton.isEnabled = state == .playing || paused
        if !active { clearHighlight() }

        announceTransition(from: previousState, to: state, detail: detail)
        previousState = state
        previousStatusDetail = detail
    }

    private func announceTransition(from old: PlaybackCoordinator.State, to new: PlaybackCoordinator.State, detail: String?) {
        if old != new {
            switch new {
            case .playing: announce(old == .paused ? "Resumed" : "Playing")
            case .paused: announce("Paused")
            case .stopped: announce("Stopped")
            case .error(let message): announce("Error: \(message)")
            case .idle where old == .playing: announce("Finished")
            default: break
            }
        }
        if let detail, detail != previousStatusDetail, detail.localizedCaseInsensitiveContains("output") {
            announce(detail)
        }
    }

    /// Posts a VoiceOver announcement for this window.
    public func announce(_ message: String) {
        lastAnnouncement = message
        UI.announce(message, from: window)
    }

    private func showError(_ error: ActionableError?) {
        displayedError = error
        guard let error else {
            errorBanner.isHidden = true
            return
        }
        errorTitleLabel.stringValue = error.title
        errorMessageLabel.stringValue = error.recoverySuggestion.isEmpty
            ? error.message
            : "\(error.message) \(error.recoverySuggestion)"
        if let action = error.action {
            let title = error.actionTitle ?? Self.defaultTitle(for: action)
            errorActionButton.title = title
            errorActionButton.setAccessibilityLabel(title.replacingOccurrences(of: "…", with: ""))
            errorActionButton.isHidden = false
        } else {
            errorActionButton.isHidden = true
        }
        errorBanner.setAccessibilityLabel("\(error.title). \(error.message)")
        errorBanner.isHidden = false
    }

    private static func defaultTitle(for action: ErrorRecoveryAction) -> String {
        switch action {
        case .openVoices: "Open Voices…"
        case .openModelSetup: "Set Up Voice…"
        case .openSettings: "Open Settings…"
        case .retryPlayback: "Retry Playback"
        case .reloadVoices: "Reload Voices"
        }
    }

    // MARK: Reading-position highlight

    private func applyHighlight(range: NSRange?, enabled: Bool) {
        lastHighlightRequest = range
        highlightEnabled = enabled
        clearHighlight()
        guard enabled, let range, range.location != NSNotFound, range.length > 0,
              let layoutManager = editor.layoutManager else { return }
        let text = editor.string
        guard !text.isEmpty, text == coordinator.spokenText,
              NSMaxRange(range) <= (text as NSString).length else { return }
        layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.highlightColor, forCharacterRange: range)
        currentHighlightRange = range
        editor.scrollRangeToVisible(range)
    }

    private func clearHighlight() {
        guard let range = currentHighlightRange else { return }
        currentHighlightRange = nil
        guard let layoutManager = editor.layoutManager else { return }
        let length = (editor.string as NSString).length
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: length))
        if clamped.length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clamped)
        }
    }

    /// Higher-contrast color when the user turned on Increase Contrast.
    public static var highlightColor: NSColor {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? NSColor.systemYellow
            : NSColor.findHighlightColor.withAlphaComponent(0.45)
    }

    private var isActive: Bool { coordinator.state == .synthesizing || coordinator.state == .playing || coordinator.state == .paused }

    // MARK: Text editing

    public func textDidChange(_ notification: Notification) {
        clearHighlight()
        updateTextControls()
    }

    public func focusTextEditor() { window?.makeFirstResponder(editor) }

    /// Focuses the editor only when the main window is (or is about to be) key with no sheet, and the user is not
    /// working in Voices, Settings, or Onboarding (for example typing a Hugging Face link).
    public func focusTextEditorIfAppropriate() {
        guard let window, window.attachedSheet == nil, !isSecondaryWindowKey else { return }
        if let key = NSApp.keyWindow, key !== window { return }
        let responder = window.firstResponder
        if responder == nil || responder === window || responder === editor {
            focusTextEditor()
        }
    }

    /// Loads `.txt`, `.md`, or `.rtf` into the editor as plain text (formatting is stripped).
    public func loadTextFile(at url: URL) throws {
        let ext = url.pathExtension.lowercased()
        guard Self.supportedTextExtensions.contains(ext) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                NSFilePathErrorKey: url.path,
                NSLocalizedDescriptionKey: "“\(url.lastPathComponent)” is not a supported text file.",
                NSLocalizedRecoverySuggestionErrorKey: "Open a .txt, .md, or .rtf file.",
            ])
        }
        let text: String
        if ext == "rtf" {
            let attributed = try NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                    documentAttributes: nil)
            text = attributed.string
        } else if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            text = utf8
        } else {
            var encoding = String.Encoding.utf8
            text = try String(contentsOf: url, usedEncoding: &encoding)
        }
        if isActive { stopPlayback() }
        editor.string = text
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
        announce("Opened \(url.lastPathComponent)")
        focusTextEditor()
    }

    private func presentFileError(_ error: any Error) {
        let alert = NSAlert(error: error)
        if let window, window.isVisible {
            alert.beginSheetModal(for: window)
        } else {
            announce(error.localizedDescription)
        }
    }

    // MARK: Actions

    @objc public func playCurrentText() { coordinator.speak(textView.string) }
    @objc public func stopPlayback() { coordinator.stop() }
    @objc public func pauseOrResume() { coordinator.togglePauseResume() }
    @objc public func skipPreviousSegment() { coordinator.skipToPreviousSegment() }
    @objc public func skipNextSegment() { coordinator.skipToNextSegment() }

    @objc public func clearText() {
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        focusTextEditor()
    }

    @objc public func reloadVoices() {
        services.refreshModelsAndDiagnostics()
        coordinator.refreshEnginesAndVoices()
        announce(coordinator.needsModelSetup ? "No voices found" : "Voices reloaded")
    }

    @objc public func increaseSpeed() { setSpeedFromShortcut(coordinator.speed + Self.speedStep) }
    @objc public func decreaseSpeed() { setSpeedFromShortcut(coordinator.speed - Self.speedStep) }
    @objc public func resetSpeed() { setSpeedFromShortcut(1.0) }

    private func setSpeedFromShortcut(_ value: Double) {
        let rounded = (value * 10).rounded() / 10
        coordinator.speed = min(max(rounded, AppSettings.speedRange.lowerBound), AppSettings.speedRange.upperBound)
        announce(String(format: "Speed %.1f times", coordinator.speed))
    }

    @objc public func openTextFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.plainText, .rtf]
        if let markdown = UTType(filenameExtension: "md") { types.append(markdown) }
        panel.allowedContentTypes = types
        panel.message = "Choose a .txt, .md, or .rtf file. It is read locally and shown as plain text."
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do { try loadTextFile(at: url) } catch { presentFileError(error) }
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    @objc public func toggleAgentGuide() {
        settings.hasDismissedAgentGuide.toggle()
        announce(settings.hasDismissedAgentGuide ? "Quick Guide hidden" : "Quick Guide shown")
    }

    @objc public func dismissAgentGuide() {
        settings.hasDismissedAgentGuide = true
        focusTextEditor()
    }

    @objc public func dismissError() {
        showError(nil)
        focusTextEditor()
    }

    @objc public func performErrorAction() {
        guard let action = displayedError?.action else { return }
        perform(action)
    }

    /// Routes an `ErrorRecoveryAction` to the matching window or command.
    public func perform(_ action: ErrorRecoveryAction) {
        switch action {
        case .openVoices: showVoicesWindow(initialTab: .catalog)
        case .openModelSetup: showOnboardingWindow()
        case .openSettings: showSettingsWindow()
        case .retryPlayback:
            if !coordinator.retryLastUtterance() { playCurrentText() }
        case .reloadVoices: reloadVoices()
        }
    }

    @objc public func toggleThinkingSignal() { services.toggleThinkingSignal() }
    @objc public func silenceThinkingSignal() {
        services.stopThinkingSignal()
        announce("Thinking bloop silenced")
    }

    @objc private func engineChanged() {
        if let id = enginePopup.selectedItem?.representedObject as? String { coordinator.selectedEngineID = id }
    }

    @objc private func voiceChanged() {
        if let id = voicePopup.selectedItem?.representedObject as? String { coordinator.selectedVoiceID = id }
    }

    @objc private func speedChanged() { coordinator.speed = speedSlider.doubleValue }

    // MARK: Secondary windows

    public var onboardingWindowController: OnboardingWindowController {
        if let existing = onboardingStorage { return existing }
        let controller = OnboardingWindowController(services: services)
        controller.onOpenVoices = { [weak self] tab in self?.showVoicesWindow(initialTab: tab) }
        onboardingStorage = controller
        return controller
    }

    public var voicesWindowController: VoiceCatalogWindowController {
        if let existing = voicesStorage { return existing }
        let controller = VoiceCatalogWindowController(services: services, coordinator: coordinator)
        controller.onShowOnboarding = { [weak self] in self?.showOnboardingWindow() }
        voicesStorage = controller
        return controller
    }

    public var settingsWindowController: SettingsWindowController {
        if let existing = settingsStorage { return existing }
        let controller = SettingsWindowController(services: services, coordinator: coordinator)
        controller.onShowGuide = { [weak self] in
            self?.settings.hasDismissedAgentGuide = false
            self?.window?.makeKeyAndOrderFront(nil)
        }
        controller.onSetUpVoice = { [weak self] in self?.showOnboardingWindow() }
        controller.onManageVoices = { [weak self] tab in self?.showVoicesWindow(initialTab: tab) }
        settingsStorage = controller
        return controller
    }

    /// True when Voices, Settings, or Onboarding is the key window.
    public var isSecondaryWindowKey: Bool {
        [onboardingStorage?.window, voicesStorage?.window, settingsStorage?.window].contains { $0?.isKeyWindow == true }
    }

    public var needsModelSetup: Bool { coordinator.needsModelSetup }

    public func showVoicesWindow(initialTab: VoiceCatalogWindowController.Tab = .catalog) {
        let controller = voicesWindowController
        controller.selectTab(initialTab)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public func showSettingsWindow() {
        let controller = settingsWindowController
        controller.reloadFromSettings()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public func showOnboardingWindow() {
        let controller = onboardingWindowController
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    @objc public func openVoicesWindow() { showVoicesWindow(initialTab: .catalog) }
    @objc public func openSettingsWindow() { showSettingsWindow() }
    @objc public func openOnboardingWindow() { showOnboardingWindow() }

    @objc public func importLocalModelFromMenu() {
        showVoicesWindow(initialTab: .localFiles)
        voicesWindowController.presentImportPanel()
    }

    // MARK: Responder / menus

    public override func cancelOperation(_ sender: Any?) {
        if isActive { stopPlayback() } else { super.cancelOperation(sender) }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(playCurrentText): playButton.isEnabled
        case #selector(stopPlayback): stopButton.isEnabled
        case #selector(clearText): clearButton.isEnabled
        case #selector(pauseOrResume): pauseResumeButton.isEnabled
        case #selector(skipNextSegment), #selector(skipPreviousSegment): isActive
        case #selector(silenceThinkingSignal): services.isThinkingSignalActive
        default: true
        }
    }

    public func windowWillClose(_ notification: Notification) {
        guard let suite = wrapperSuiteName else { return }
        wrapperSuiteName = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
}

// MARK: - Plain-text editor

private final class PlainTextView: NSTextView {
    var onTextSet: (() -> Void)?
    var onEscape: (() -> Bool)?
    var onFileDrop: ((URL) -> Bool)?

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
        } else if let data = pasteboard.data(forType: .html),
                  let text = NSAttributedString(html: data, documentAttributes: nil)?.string {
            insertText(text, replacementRange: selectedRange())
        } else {
            pasteAsPlainText(sender)
        }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first(where: { MainWindowController.supportedTextExtensions.contains($0.pathExtension.lowercased()) }) {
            return onFileDrop?(url) ?? false
        }
        if let plain = pasteboard.string(forType: .string) {
            let point = convert(sender.draggingLocation, from: nil)
            let index = characterIndexForInsertion(at: point)
            insertText(plain, replacementRange: NSRange(location: min(index, (string as NSString).length), length: 0))
            return true
        }
        return super.performDragOperation(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if onEscape?() != true { super.cancelOperation(sender) }
    }
}

// MARK: - Shared UI helpers (internal to LocalTTSUI)

/// A flipped container so scrollable stacks start at the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A checkbox whose (long) title wraps to the available width instead of truncating.
final class WrappingCheckbox: NSButton {
    private var lastWidth: CGFloat = 0

    override var intrinsicContentSize: NSSize {
        guard let cell, bounds.width > 0 else { return super.intrinsicContentSize }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: 10_000))
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(size.height))
    }

    override func layout() {
        super.layout()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    static func make(title: String, id: String, label: String, target: AnyObject?, action: Selector) -> WrappingCheckbox {
        let box = WrappingCheckbox(checkboxWithTitle: title, target: target, action: action)
        box.cell?.wraps = true
        box.cell?.lineBreakMode = .byWordWrapping
        box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        UI.identify(box, id: id, label: label, help: title)
        return box
    }
}

@MainActor
enum UI {
    static func label(_ string: String, font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
                      color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: string)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    static func wrapping(_ string: String, font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
                         color: NSColor = .labelColor, selectable: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: string)
        field.font = font
        field.textColor = color
        field.isSelectable = selectable
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    static func header(_ string: String) -> NSTextField {
        let field = label(string, font: .boldSystemFont(ofSize: NSFont.systemFontSize + 1))
        field.setAccessibilityRole(.staticText)
        return field
    }

    static func symbol(_ name: String, color: NSColor) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        view.contentTintColor = color
        view.setAccessibilityElement(false)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    static func vstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    static func identify(_ view: NSView, id: String, label: String, help: String? = nil) {
        view.setAccessibilityIdentifier(id)
        view.setAccessibilityLabel(label)
        if let help {
            view.toolTip = help
            view.setAccessibilityHelp(help)
        }
    }

    static func configure(_ button: NSButton, title: String, symbol: String? = nil, id: String, label: String,
                          help: String? = nil, target: AnyObject?, action: Selector) {
        button.title = title
        button.target = target
        button.action = action
        button.bezelStyle = .push
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
        }
        identify(button, id: id, label: label, help: help)
    }

    static func button(_ title: String, symbol: String? = nil, id: String, label: String? = nil, help: String? = nil,
                       target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton()
        configure(button, title: title, symbol: symbol, id: id, label: label ?? title.replacingOccurrences(of: "…", with: ""),
                  help: help, target: target, action: action)
        return button
    }

    /// Turns `box` into a rounded, tinted banner containing `content`.
    static func makeBanner(_ box: NSBox, content: NSView, tint: NSColor, id: String, label: String) {
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 8
        box.borderWidth = 1
        box.borderColor = tint.withAlphaComponent(0.35)
        box.fillColor = tint.withAlphaComponent(0.08)
        box.contentViewMargins = .zero
        let container = NSView()
        box.contentView = container
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        box.setAccessibilityElement(true)
        box.setAccessibilityRole(.group)
        box.setAccessibilityIdentifier(id)
        box.setAccessibilityLabel(label)
    }

    /// A vertical stack inside a scroll view whose document view tracks the scroll view's width.
    static func scrollingStack(spacing: CGFloat = 12, inset: CGFloat = 16) -> (scroll: NSScrollView, stack: NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        let stack = vstack([], spacing: spacing)
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: inset),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -inset),
        ])
        return (scroll, stack)
    }

    /// Adds `view` to a vertical stack and pins it to the stack's full width.
    static func addFullWidth(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func pin(_ view: NSView, in container: NSView, inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -inset),
        ])
    }

    static func announce(_ message: String, from window: NSWindow?) {
        guard let window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    static func copyToPasteboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    static func revealInFinder(_ url: URL, createIfMissing: Bool = true) {
        if createIfMissing {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
