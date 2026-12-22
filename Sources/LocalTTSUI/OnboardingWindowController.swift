import AppKit
import Combine
import LocalTTSCore

/// First-start setup: explains that voice models are separate from LocalTTS, where they live, and offers three
/// user-initiated ways to add one. Nothing here touches the network.
@MainActor
public final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    public let services: LocalTTSServices

    /// Called with the Voices tab to open. Set by the main window.
    public var onOpenVoices: ((VoiceCatalogWindowController.Tab) -> Void)?

    public let titleLabel = NSTextField(labelWithString: ModelDisclosureCopy.firstStartTitle)
    public let bodyLabel = NSTextField(wrappingLabelWithString: ModelDisclosureCopy.firstStartBody)
    public let storageCalloutLabel = NSTextField(wrappingLabelWithString: "")
    public let storagePathLabel = NSTextField(wrappingLabelWithString: "")
    public let disclaimerLabel = NSTextField(wrappingLabelWithString: ModelDisclosureCopy.legalDisclaimerShort)
    public private(set) var acknowledgmentCheckbox: NSButton!
    public let browseButton = NSButton()
    public let localButton = NSButton()
    public let huggingFaceButton = NSButton()
    public let skipButton = NSButton()

    private var subscriptions: Set<AnyCancellable> = []

    public init(services: LocalTTSServices) {
        self.services = services
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Set Up a Voice Model"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setAccessibilityIdentifier("onboardingWindow")
        window.center()
        makeContent(in: window)
        bind()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(services:)") }

    /// Every piece of disclosure text shown in this window, in reading order.
    public var disclosureText: String {
        [titleLabel.stringValue, bodyLabel.stringValue, storageCalloutLabel.stringValue, storagePathLabel.stringValue,
         disclaimerLabel.stringValue, acknowledgmentCheckbox.title].joined(separator: "\n")
    }

    private func makeContent(in window: NSWindow) {
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.setAccessibilityIdentifier("onboardingTitle")
        titleLabel.setAccessibilityRole(.staticText)
        bodyLabel.font = .systemFont(ofSize: 13)
        bodyLabel.setAccessibilityIdentifier("onboardingBody")
        bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        storageCalloutLabel.stringValue = "Models are stored outside LocalTTS.app, never inside the app bundle or the source repository:"
        storageCalloutLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        storageCalloutLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        storagePathLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        storagePathLabel.isSelectable = true
        storagePathLabel.setAccessibilityIdentifier("onboardingStoragePath")
        storagePathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let calloutText = UI.vstack([storageCalloutLabel, storagePathLabel], spacing: 3)
        storageCalloutLabel.widthAnchor.constraint(equalTo: calloutText.widthAnchor).isActive = true
        storagePathLabel.widthAnchor.constraint(equalTo: calloutText.widthAnchor).isActive = true
        let calloutRow = UI.hstack([UI.symbol("externaldrive", color: .secondaryLabelColor), calloutText])
        calloutRow.alignment = .top
        let callout = NSBox()
        UI.makeBanner(callout, content: calloutRow, tint: .secondaryLabelColor, id: "onboardingStorageCallout",
                      label: "Model storage location")

        disclaimerLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        disclaimerLabel.textColor = .secondaryLabelColor
        disclaimerLabel.setAccessibilityIdentifier("onboardingDisclaimer")
        disclaimerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let checkbox = WrappingCheckbox.make(title: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             id: "acknowledgmentCheckbox",
                                             label: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             target: self, action: #selector(acknowledgmentChanged))
        acknowledgmentCheckbox = checkbox

        UI.configure(browseButton, title: "Browse Curated Voices & Download…", symbol: "list.bullet.rectangle",
                     id: "onboardingBrowseButton", label: "Browse Curated Voices and Download",
                     help: "Browse a built-in, offline list of voices. Nothing downloads until you click Download.",
                     target: self, action: #selector(browseCatalog))
        browseButton.bezelColor = .controlAccentColor
        UI.configure(localButton, title: "Select / Import Local Model…", symbol: "folder",
                     id: "onboardingLocalButton", label: "Select or Import Local Model",
                     help: "Link a Piper .onnx model already on your Mac, or copy it into the managed folder.",
                     target: self, action: #selector(openLocalFiles))
        UI.configure(huggingFaceButton, title: "Paste Hugging Face Link…", symbol: "link",
                     id: "onboardingHFButton", label: "Paste Hugging Face Link",
                     help: "Inspect a Piper voice link on huggingface.co before deciding to download it.",
                     target: self, action: #selector(openHuggingFace))
        let actions = UI.vstack([browseButton, localButton, huggingFaceButton], spacing: 8)
        for button in [browseButton, localButton, huggingFaceButton] {
            button.widthAnchor.constraint(equalTo: actions.widthAnchor).isActive = true
            button.alignment = .left
        }

        UI.configure(skipButton, title: "Skip for Now", id: "onboardingSkipButton", label: "Skip for Now",
                     help: "Close this window. The setup banner stays in the main window.",
                     target: self, action: #selector(skip))
        skipButton.keyEquivalent = "\u{1b}"
        let footer = UI.hstack([UI.spacer(), skipButton])

        let stack = UI.vstack([], spacing: 12)
        for view in [titleLabel, bodyLabel, callout, disclaimerLabel, checkbox, actions, footer] as [NSView] {
            UI.addFullWidth(view, to: stack)
        }
        stack.setCustomSpacing(6, after: titleLabel)
        let content = NSView()
        window.contentView = content
        UI.pin(stack, in: content, inset: 24)

        let order: [NSView] = [checkbox, browseButton, localButton, huggingFaceButton, skipButton]
        window.autorecalculatesKeyViewLoop = false
        for (index, view) in order.enumerated() { view.nextKeyView = order[(index + 1) % order.count] }
        window.initialFirstResponder = browseButton
    }

    private func bind() {
        services.settings.$hasAcknowledgedSeparateModels.sink { [weak self] acknowledged in
            self?.acknowledgmentCheckbox.state = acknowledged ? .on : .off
        }.store(in: &subscriptions)
        refreshStoragePath()
    }

    private func refreshStoragePath() {
        storagePathLabel.stringValue = services.voiceManager.modelsDirectory.path
        storagePathLabel.setAccessibilityLabel("Models folder: \(services.voiceManager.modelsDirectory.path)")
    }

    public override func showWindow(_ sender: Any?) {
        refreshStoragePath()
        super.showWindow(sender)
    }

    // MARK: Actions

    @objc public func acknowledgmentChanged() {
        services.settings.hasAcknowledgedSeparateModels = acknowledgmentCheckbox.state == .on
    }

    @objc public func browseCatalog() { route(.catalog) }
    @objc public func openLocalFiles() { route(.localFiles) }
    @objc public func openHuggingFace() { route(.huggingFace) }

    private func route(_ tab: VoiceCatalogWindowController.Tab) {
        services.settings.hasCompletedOnboarding = true
        window?.orderOut(nil)
        onOpenVoices?(tab)
    }

    /// Dismisses without changing anything; the main window keeps its inline no-model banner.
    @objc public func skip() {
        window?.orderOut(nil)
    }
}
