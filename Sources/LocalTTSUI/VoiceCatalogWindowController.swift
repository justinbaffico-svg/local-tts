import AppKit
import Combine
import LocalTTSCore
import UniformTypeIdentifiers

/// Voices & Models: an offline curated catalog, an advanced Hugging Face link inspector, and local-file
/// linking/importing with live folder diagnostics. Network access only ever follows an explicit click.
@MainActor
public final class VoiceCatalogWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    public enum Tab: Int, CaseIterable {
        case catalog = 0, huggingFace = 1, localFiles = 2

        public var title: String {
            switch self {
            case .catalog: "Curated Voices"
            case .huggingFace: "Hugging Face Link"
            case .localFiles: "Local Files & Manual Setup"
            }
        }
    }

    public enum CatalogFilter: Int {
        case all = 0, installed = 1, available = 2
    }

    public let services: LocalTTSServices
    public let coordinator: PlaybackCoordinator
    public var onShowOnboarding: (() -> Void)?
    public var openExternalURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    public let tabView = NSTabView()

    // MARK: Catalog tab controls
    public let catalogSearchField = NSSearchField()
    public let catalogFilterControl = NSSegmentedControl(labels: ["All", "Installed", "Available"],
                                                         trackingMode: .selectOne, target: nil, action: nil)
    public private(set) var catalogAcknowledgeCheckbox: NSButton!
    public let catalogAcknowledgeWarningLabel = NSTextField(wrappingLabelWithString:
        "Tick the acknowledgment above to enable downloads.")
    public let catalogStatusLabel = NSTextField(wrappingLabelWithString: "")
    public private(set) var catalogRows: [CatalogVoiceRowView] = []

    // MARK: Hugging Face tab controls
    public let hfURLField = NSTextField()
    public let hfInspectButton = NSButton()
    public let hfSpinner = NSProgressIndicator()
    public let hfPresetPopup = NSPopUpButton()
    public let hfBrowseEnglishButton = NSButton()
    public let hfBrowseAllLanguagesButton = NSButton()
    public let hfSearchHuggingFaceButton = NSButton()
    public let hfErrorLabel = NSTextField(wrappingLabelWithString: "")
    public let hfResultCard = NSBox()
    public let hfNameValue = NSTextField(wrappingLabelWithString: "")
    public let hfRepoValue = NSTextField(wrappingLabelWithString: "")
    public let hfRevisionValue = NSTextField(wrappingLabelWithString: "")
    public let hfSampleRateValue = NSTextField(wrappingLabelWithString: "")
    public let hfPhonemeValue = NSTextField(wrappingLabelWithString: "")
    public let hfSizeValue = NSTextField(wrappingLabelWithString: "")
    public let hfSourceValue = NSTextField(wrappingLabelWithString: "")
    public let hfLicenseValue = NSTextField(wrappingLabelWithString: "")
    public let hfLineageValue = NSTextField(wrappingLabelWithString: "")
    public let hfWarningsBox = NSBox()
    public let hfWarningsLabel = NSTextField(wrappingLabelWithString: "")
    public private(set) var hfAcknowledgeCheckbox: NSButton!
    public let hfDownloadButton = NSButton()
    public let hfProgressIndicator = NSProgressIndicator()
    public let hfProgressLabel = NSTextField(labelWithString: "")
    public let hfCancelButton = NSButton()
    public let hfRetryButton = NSButton()
    public let hfInstallStatusLabel = NSTextField(wrappingLabelWithString: "")
    public private(set) var resolvedModel: ResolvedHuggingFaceModel?
    public private(set) var isInspecting = false

    // MARK: Local files tab controls
    public let modelsPathLabel = NSTextField(wrappingLabelWithString: "")
    public let revealModelsFolderButton = NSButton()
    public let copyModelsPathButton = NSButton()
    public let manualInstructionsLabel = NSTextField(wrappingLabelWithString: "")
    public let localBrowseEnglishButton = NSButton()
    public let localSearchHuggingFaceButton = NSButton()
    public let selectExistingModelButton = NSButton()
    public let importModelButton = NSButton()
    public let localResultLabel = NSTextField(wrappingLabelWithString: "")
    public let linkedModelsContainer = UI.vstack([], spacing: 6)
    public let diagnosticsContainer = UI.vstack([], spacing: 8)
    public let rescanDiagnosticsButton = NSButton()
    public private(set) var displayedDiagnosticIssues: [ModelDiagnosticIssue] = []

    private var installStates: [String: VoiceInstallState] = [:]
    private var selectedVoiceID: String = ""
    private var acknowledged = false
    private var hfInspectGeneration: UInt64 = 0
    private var hfInspectTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    public init(services: LocalTTSServices, coordinator: PlaybackCoordinator? = nil) {
        self.services = services
        self.coordinator = coordinator ?? services.coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Voices & Models"
        window.contentMinSize = NSSize(width: 640, height: 440)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("LocalTTSVoicesWindow")
        window.setAccessibilityIdentifier("voicesWindow")
        window.center()
        makeContent(in: window)
        bind()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(services:)") }

    // MARK: Tabs

    public var selectedTab: Tab {
        guard let item = tabView.selectedTabViewItem else { return .catalog }
        return Tab(rawValue: tabView.indexOfTabViewItem(item)) ?? .catalog
    }

    public func selectTab(_ tab: Tab) {
        tabView.selectTabViewItem(at: tab.rawValue)
        if tab == .localFiles { refreshLocalTab() }
    }

    public override func showWindow(_ sender: Any?) {
        refreshLocalTab()
        super.showWindow(sender)
    }

    private func makeContent(in window: NSWindow) {
        tabView.setAccessibilityIdentifier("voicesTabView")
        tabView.setAccessibilityLabel("Voice sources")
        let builders: [(Tab, () -> NSView)] = [
            (.catalog, makeCatalogTab), (.huggingFace, makeHuggingFaceTab), (.localFiles, makeLocalFilesTab),
        ]
        for (tab, build) in builders {
            let item = NSTabViewItem(identifier: tab.rawValue)
            item.label = tab.title
            let container = NSView()
            UI.pin(build(), in: container)
            item.view = container
            tabView.addTabViewItem(item)
        }
        let content = NSView()
        window.contentView = content
        UI.pin(tabView, in: content, inset: 12)
    }

    // MARK: Tab 0: Curated catalog

    private func makeCatalogTab() -> NSView {
        let privacy = UI.vstack([
            UI.wrapping("Browsing this list is 100% offline. LocalTTS contacts a model host only when you click "
                + "Download or Online Sample.", font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)),
            UI.wrapping(ModelDisclosureCopy.preDownloadReminder, font: .systemFont(ofSize: NSFont.smallSystemFontSize)),
            UI.wrapping(ModelDisclosureCopy.legalDisclaimerShort, font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                        color: .secondaryLabelColor),
        ], spacing: 4)
        for view in privacy.arrangedSubviews { view.widthAnchor.constraint(equalTo: privacy.widthAnchor).isActive = true }
        let privacyBox = NSBox()
        UI.makeBanner(privacyBox, content: privacy, tint: .systemBlue, id: "catalogPrivacyStrip", label: "Offline browsing notice")

        catalogSearchField.placeholderString = "Search voices, styles, or licenses"
        UI.identify(catalogSearchField, id: "catalogSearchField", label: "Search voices")
        catalogSearchField.target = self
        catalogSearchField.action = #selector(catalogFilterChanged)
        catalogFilterControl.selectedSegment = 0
        catalogFilterControl.target = self
        catalogFilterControl.action = #selector(catalogFilterChanged)
        UI.identify(catalogFilterControl, id: "catalogFilterControl", label: "Filter voices",
                    help: "Show all voices, only installed voices, or only voices available to download.")
        let searchRow = UI.hstack([catalogSearchField, catalogFilterControl])
        catalogSearchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let checkbox = WrappingCheckbox.make(title: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             id: "catalogAcknowledgeCheckbox",
                                             label: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             target: self, action: #selector(catalogAcknowledgmentChanged))
        catalogAcknowledgeCheckbox = checkbox
        catalogAcknowledgeWarningLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        catalogAcknowledgeWarningLabel.textColor = .systemOrange
        catalogAcknowledgeWarningLabel.setAccessibilityIdentifier("catalogAcknowledgeWarning")
        catalogStatusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        catalogStatusLabel.setAccessibilityIdentifier("catalogStatusLabel")
        catalogStatusLabel.isHidden = true

        let (scroll, rowsStack) = UI.scrollingStack(spacing: 10, inset: 4)
        scroll.borderType = .bezelBorder
        scroll.setAccessibilityIdentifier("catalogList")
        scroll.setAccessibilityLabel("Curated voices")
        for entry in services.voiceManager.catalog {
            let row = CatalogVoiceRowView(entry: entry)
            row.onPreview = { [weak self] id in self?.previewVoice(voiceID: id) }
            row.onPrimary = { [weak self] id in self?.performPrimaryAction(voiceID: id) }
            row.onUse = { [weak self] id in self?.useVoice(voiceID: id) }
            row.onRemove = { [weak self] id in self?.requestRemove(voiceID: id) }
            row.onOpenSource = { [weak self] id in
                guard let self, let entry = self.entry(for: id) else { return }
                _ = self.openExternalURL(entry.browseFolderURL)
            }
            catalogRows.append(row)
            UI.addFullWidth(row, to: rowsStack)
        }

        let stack = UI.vstack([], spacing: 10)
        for view in [privacyBox, searchRow, checkbox, catalogAcknowledgeWarningLabel, catalogStatusLabel, scroll] as [NSView] {
            UI.addFullWidth(view, to: stack)
        }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        let container = NSView()
        UI.pin(stack, in: container, inset: 12)
        return container
    }

    public func rowView(for voiceID: String) -> CatalogVoiceRowView? {
        catalogRows.first { $0.entry.id == voiceID }
    }

    public var visibleCatalogVoiceIDs: [String] {
        catalogRows.filter { !$0.isHidden }.map(\.entry.id)
    }

    @objc public func catalogFilterChanged() { applyCatalogFilter() }

    public func applyCatalogFilter() {
        let query = catalogSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filter = CatalogFilter(rawValue: catalogFilterControl.selectedSegment) ?? .all
        for row in catalogRows {
            let entry = row.entry
            let haystack = [entry.displayName, entry.id, entry.languageLabel, entry.styleSummary, entry.licenseName,
                            entry.sourceLabel].joined(separator: " ").lowercased()
            let matchesQuery = query.isEmpty || haystack.contains(query)
            let installed: Bool = if case .installed? = installStates[entry.id] { true } else { false }
            let matchesFilter: Bool = switch filter {
            case .all: true
            case .installed: installed
            case .available: !installed
            }
            row.isHidden = !(matchesQuery && matchesFilter)
        }
    }

    @objc public func catalogAcknowledgmentChanged() {
        services.settings.hasAcknowledgedSeparateModels = catalogAcknowledgeCheckbox.state == .on
    }

    private func refreshCatalogRows() {
        for row in catalogRows {
            row.update(state: installStates[row.entry.id] ?? .notInstalled,
                       isSelected: row.entry.id == selectedVoiceID,
                       acknowledged: acknowledged)
        }
        catalogAcknowledgeWarningLabel.isHidden = acknowledged
        applyCatalogFilter()
    }

    private func showCatalogStatus(_ message: String?, isError: Bool = false) {
        catalogStatusLabel.stringValue = message ?? ""
        catalogStatusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        catalogStatusLabel.isHidden = (message ?? "").isEmpty
        if let message { UI.announce(message, from: window) }
    }

    private func entry(for voiceID: String) -> CatalogVoiceEntry? {
        services.voiceManager.catalog.first { $0.id == voiceID }
    }

    /// Starts a download, passing the catalog checkbox state as the explicit acknowledgment.
    public func download(voiceID: String) {
        guard let entry = entry(for: voiceID) else { return }
        services.voiceManager.downloadVoice(entry, acknowledgedSourceAndLicense: catalogAcknowledgeCheckbox.state == .on)
    }

    public func cancelDownload(voiceID: String) {
        services.voiceManager.cancelDownload(voiceID: voiceID)
        showCatalogStatus("Download canceled. Partial files were removed.")
    }

    public func retryDownload(voiceID: String) {
        guard let entry = entry(for: voiceID) else { return }
        services.voiceManager.retryDownload(entry, acknowledgedSourceAndLicense: catalogAcknowledgeCheckbox.state == .on)
    }

    public func performPrimaryAction(voiceID: String) {
        guard let row = rowView(for: voiceID) else { return }
        switch row.primaryRole {
        case .download: download(voiceID: voiceID)
        case .cancel: cancelDownload(voiceID: voiceID)
        case .retry: retryDownload(voiceID: voiceID)
        case .none: break
        }
    }

    public func useVoice(voiceID: String) {
        if !coordinator.availableVoices.contains(where: { $0.id == voiceID }) {
            coordinator.refreshEnginesAndVoices()
        }
        guard coordinator.availableVoices.contains(where: { $0.id == voiceID }) else {
            showCatalogStatus("That voice is not available to the current engine yet. Try Reload Voices.", isError: true)
            return
        }
        coordinator.selectedVoiceID = voiceID
        showCatalogStatus("Now using \(entry(for: voiceID)?.displayName ?? voiceID).")
    }

    /// Installed: synthesizes the sample phrase offline. Not installed: fetches the online sample, only on this explicit click.
    public func previewVoice(voiceID: String) {
        guard let entry = entry(for: voiceID) else { return }
        if case .installed? = installStates[voiceID] {
            if !coordinator.availableVoices.contains(where: { $0.id == voiceID }) { coordinator.refreshEnginesAndVoices() }
            coordinator.speakExternal(entry.samplePhrase, voiceIDOverride: voiceID, interrupt: true, sourceLabel: "Voice Preview")
            showCatalogStatus("Previewing \(entry.displayName) locally.")
            return
        }
        showCatalogStatus("Fetching the online sample for \(entry.displayName)…")
        let manager = services.voiceManager
        let player = services.samplePlayer
        Task { [weak self] in
            do {
                let data = try await manager.previewOnlineSample(for: entry)
                try player.play(data: data)
                self?.showCatalogStatus("Playing the online sample for \(entry.displayName).")
            } catch {
                self?.showCatalogStatus("Could not play the online sample: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func requestRemove(voiceID: String) {
        guard let entry = entry(for: voiceID),
              case let .installed(_, linked)? = services.voiceManager.states[voiceID]
        else {
            showCatalogStatus("That voice is not currently installed.", isError: true)
            return
        }
        guard let window, window.isVisible else {
            removeVoice(voiceID: voiceID, expectedLinked: linked)
            return
        }
        let alert = NSAlert()
        alert.messageText = linked ? "Unlink \(entry.displayName)?" : "Remove \(entry.displayName)?"
        alert.informativeText = linked
            ? "LocalTTS will stop using this model. Your original files are not touched."
            : "The voice files are deleted from the managed models folder. You can download the voice again later."
        alert.addButton(withTitle: linked ? "Unlink" : "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removeVoice(voiceID: voiceID, expectedLinked: linked)
        }
    }

    /// Deletes a managed voice, or unlinks an externally linked one (its files are never deleted).
    public func removeVoice(voiceID: String, expectedLinked: Bool? = nil) {
        do {
            try services.voiceManager.removeVoice(id: voiceID, expectedLinked: expectedLinked)
            showCatalogStatus("Removed \(entry(for: voiceID)?.displayName ?? voiceID).")
        } catch {
            let suggestion = (error as? LocalizedError)?.recoverySuggestion.map { " \($0)" } ?? ""
            showCatalogStatus("\(error.localizedDescription)\(suggestion)", isError: true)
        }
    }

    // MARK: Tab 1: Hugging Face link

    private func makeHuggingFaceTab() -> NSView {
        let intro = UI.wrapping(
            "Advanced: paste a link on https://huggingface.co to a Piper .onnx file, a single-voice folder, or an "
            + "unambiguous single-voice repository. Inspecting reads only small metadata (listings, the .onnx.json config, "
            + "and the model card). It never downloads model weights and never runs downloaded code.")
        hfURLField.placeholderString = "https://huggingface.co/<owner>/<repo>/resolve/main/.../voice.onnx"
        UI.identify(hfURLField, id: "hfURLField", label: "Hugging Face link")
        hfURLField.target = self
        hfURLField.action = #selector(inspectButtonClicked)
        hfURLField.delegate = self
        hfURLField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        UI.configure(hfInspectButton, title: "Inspect Link", symbol: "magnifyingglass", id: "hfInspectButton",
                     label: "Inspect Link", help: "Read the link's metadata without downloading the model.",
                     target: self, action: #selector(inspectButtonClicked))
        hfSpinner.style = .spinning
        hfSpinner.controlSize = .small
        hfSpinner.isDisplayedWhenStopped = false
        hfSpinner.setAccessibilityIdentifier("hfSpinner")
        hfSpinner.setAccessibilityLabel("Inspecting link")
        let urlRow = UI.hstack([hfURLField, hfInspectButton, hfSpinner])

        hfErrorLabel.textColor = .systemRed
        hfErrorLabel.isSelectable = true
        hfErrorLabel.setAccessibilityIdentifier("hfErrorLabel")
        hfErrorLabel.isHidden = true

        let grid = NSGridView(views: [
            [UI.label("Voice:"), hfNameValue], [UI.label("Repository:"), hfRepoValue], [UI.label("Revision:"), hfRevisionValue],
            [UI.label("Sample rate:"), hfSampleRateValue], [UI.label("Phonemes:"), hfPhonemeValue], [UI.label("Size:"), hfSizeValue],
            [UI.label("Source:"), hfSourceValue], [UI.label("License:"), hfLicenseValue], [UI.label("Lineage:"), hfLineageValue],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 96
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        let valueIDs = ["hfNameValue", "hfRepoValue", "hfRevisionValue", "hfSampleRateValue", "hfPhonemeValue",
                        "hfSizeValue", "hfSourceValue", "hfLicenseValue", "hfLineageValue"]
        for (field, id) in zip(hfValueFields, valueIDs) {
            field.isSelectable = true
            field.setAccessibilityIdentifier(id)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        hfWarningsLabel.setAccessibilityIdentifier("hfWarningsLabel")
        hfWarningsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let warningRow = UI.hstack([UI.symbol("exclamationmark.triangle.fill", color: .systemOrange), hfWarningsLabel])
        warningRow.alignment = .top
        UI.makeBanner(hfWarningsBox, content: warningRow, tint: .systemOrange, id: "hfWarningsBox", label: "Warnings")

        let checkbox = WrappingCheckbox.make(title: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             id: "hfAcknowledgeCheckbox",
                                             label: ModelDisclosureCopy.acknowledgmentCheckboxTitle,
                                             target: self, action: #selector(hfAcknowledgmentChanged))
        hfAcknowledgeCheckbox = checkbox
        UI.configure(hfDownloadButton, title: "Download & Install", symbol: "arrow.down.circle", id: "hfDownloadButton",
                     label: "Download and Install", help: "Download this voice into the managed models folder.",
                     target: self, action: #selector(downloadResolvedModel))
        hfDownloadButton.bezelColor = .controlAccentColor
        hfProgressIndicator.style = .bar
        hfProgressIndicator.minValue = 0
        hfProgressIndicator.maxValue = 100
        hfProgressIndicator.isIndeterminate = false
        hfProgressIndicator.setAccessibilityIdentifier("hfProgressIndicator")
        hfProgressIndicator.setAccessibilityLabel("Download progress")
        hfProgressIndicator.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        hfProgressLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        hfProgressLabel.setAccessibilityIdentifier("hfProgressLabel")
        UI.configure(hfCancelButton, title: "Cancel", id: "hfCancelButton", label: "Cancel download",
                     target: self, action: #selector(cancelResolvedDownload))
        UI.configure(hfRetryButton, title: "Retry", id: "hfRetryButton", label: "Retry download",
                     target: self, action: #selector(retryResolvedDownload))
        let downloadRow = UI.hstack([hfDownloadButton, hfProgressIndicator, hfProgressLabel, hfCancelButton, hfRetryButton])
        hfInstallStatusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hfInstallStatusLabel.setAccessibilityIdentifier("hfInstallStatusLabel")

        let cardStack = UI.vstack([], spacing: 10)
        for view in [grid, hfWarningsBox, checkbox, downloadRow, hfInstallStatusLabel] as [NSView] {
            UI.addFullWidth(view, to: cardStack)
        }
        UI.makeBanner(hfResultCard, content: cardStack, tint: .secondaryLabelColor, id: "hfResultCard", label: "Resolved voice")
        hfResultCard.isHidden = true

        hfPresetPopup.removeAllItems()
        let placeholderItem = NSMenuItem(title: "Choose a common Piper voice link…", action: nil, keyEquivalent: "")
        placeholderItem.representedObject = nil
        hfPresetPopup.menu?.addItem(placeholderItem)
        for preset in HuggingFaceDiscoveryLinks.commonVoicePresets {
            let item = NSMenuItem(title: preset.title, action: nil, keyEquivalent: "")
            item.representedObject = preset.voiceID
            item.toolTip = "\(preset.subtitle)\n\(preset.url.absoluteString)"
            hfPresetPopup.menu?.addItem(item)
        }
        hfPresetPopup.selectItem(at: 0)
        hfPresetPopup.target = self
        hfPresetPopup.action = #selector(hfPresetSelected)
        UI.identify(hfPresetPopup, id: "hfPresetPopup", label: "Common Piper voice links",
                    help: "Select a common Piper voice to fill the link field without contacting the network.")
        hfPresetPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)

        UI.configure(hfBrowseEnglishButton, title: "Browse English Voices", symbol: "safari", id: "hfBrowseEnglishButton",
                     label: "Browse English Piper voices on Hugging Face",
                     help: "Open the English folder of rhasspy/piper-voices in your browser.",
                     target: self, action: #selector(openPiperEnglishBrowse))
        UI.configure(hfBrowseAllLanguagesButton, title: "All Languages", symbol: "globe", id: "hfBrowseAllLanguagesButton",
                     label: "Browse all Piper voice languages on Hugging Face",
                     help: "Open the rhasspy/piper-voices repository in your browser.",
                     target: self, action: #selector(openPiperAllLanguagesBrowse))
        UI.configure(hfSearchHuggingFaceButton, title: "Search Hugging Face", symbol: "magnifyingglass",
                     id: "hfSearchHuggingFaceButton", label: "Search Hugging Face for Piper models",
                     help: "Open Hugging Face model search for Piper voices in your browser.",
                     target: self, action: #selector(openHuggingFacePiperSearch))
        for button in [hfBrowseEnglishButton, hfBrowseAllLanguagesButton, hfSearchHuggingFaceButton] {
            button.controlSize = .small
        }
        let browseRow = UI.hstack([hfBrowseEnglishButton, hfBrowseAllLanguagesButton, hfSearchHuggingFaceButton, UI.spacer()])
        let discoveryTip = UI.wrapping(
            "Selecting a preset only fills the link field (offline). Search results include third-party repositories; review each model's license and lineage before downloading.",
            font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
        let discoveryStack = UI.vstack([hfPresetPopup, browseRow, discoveryTip], spacing: 8)
        for view in discoveryStack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: discoveryStack.widthAnchor).isActive = true
        }
        let discoveryBox = NSBox()
        UI.makeBanner(discoveryBox, content: discoveryStack, tint: .systemBlue, id: "hfDiscoveryBox",
                      label: "Find Piper voice links")

        let (scroll, stack) = UI.scrollingStack(spacing: 12, inset: 12)
        for view in [intro, urlRow, discoveryBox, hfErrorLabel, hfResultCard] as [NSView] {
            UI.addFullWidth(view, to: stack)
        }
        return scroll
    }

    @objc private func hfPresetSelected() {
        guard let voiceID = hfPresetPopup.selectedItem?.representedObject as? String else { return }
        applyCommonPreset(voiceID: voiceID)
    }

    /// Fills `hfURLField` from a pre-populated preset without touching the network.
    public func applyCommonPreset(voiceID: String) {
        guard let preset = HuggingFaceDiscoveryLinks.commonVoicePresets.first(where: { $0.voiceID == voiceID }) else {
            return
        }
        hfURLField.stringValue = preset.url.absoluteString
        invalidateHuggingFaceResult()
        if let index = hfPresetPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == voiceID }) {
            hfPresetPopup.selectItem(at: index)
        }
        UI.announce("Filled link for \(preset.title). Click Inspect Link to check metadata.", from: window)
    }

    @objc private func openPiperEnglishBrowse() {
        _ = openExternalURL(HuggingFaceDiscoveryLinks.piperVoicesEnglishURL)
    }

    @objc private func openPiperAllLanguagesBrowse() {
        _ = openExternalURL(HuggingFaceDiscoveryLinks.piperVoicesRepoURL)
    }

    @objc private func openHuggingFacePiperSearch() {
        _ = openExternalURL(HuggingFaceDiscoveryLinks.huggingFacePiperSearchURL)
    }

    private var hfValueFields: [NSTextField] {
        [hfNameValue, hfRepoValue, hfRevisionValue, hfSampleRateValue, hfPhonemeValue, hfSizeValue,
         hfSourceValue, hfLicenseValue, hfLineageValue]
    }

    public func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextField) === hfURLField else { return }
        invalidateHuggingFaceResult()
    }

    private func invalidateHuggingFaceResult() {
        hfInspectGeneration &+= 1
        hfInspectTask?.cancel()
        hfInspectTask = nil
        isInspecting = false
        hfInspectButton.isEnabled = true
        hfSpinner.stopAnimation(nil)
        resolvedModel = nil
        hfResultCard.isHidden = true
        hfErrorLabel.isHidden = true
        hfAcknowledgeCheckbox.state = .off
        hfDownloadButton.title = "Download & Install"
        hfDownloadButton.isEnabled = false
    }

    @objc private func inspectButtonClicked() {
        guard !isInspecting else { return }
        let value = hfURLField.stringValue
        hfInspectTask?.cancel()
        hfInspectTask = Task { [weak self] in await self?.inspectHuggingFaceURL(value) }
    }

    /// Resolves a Hugging Face link (metadata only) and shows the result card or an actionable error.
    public func inspectHuggingFaceURL(_ urlString: String) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if hfURLField.stringValue != trimmed { hfURLField.stringValue = trimmed }
        hfInspectGeneration &+= 1
        let generation = hfInspectGeneration
        resolvedModel = nil
        hfResultCard.isHidden = true
        hfErrorLabel.isHidden = true
        hfAcknowledgeCheckbox.state = .off
        hfDownloadButton.title = "Download & Install"
        guard !trimmed.isEmpty else {
            showHFError(message: "Paste a Hugging Face link first.",
                        suggestion: HuggingFaceResolveError.invalidURL("").recoverySuggestion)
            return
        }
        isInspecting = true
        hfInspectButton.isEnabled = false
        hfSpinner.startAnimation(nil)
        defer {
            if hfInspectGeneration == generation {
                isInspecting = false
                hfInspectButton.isEnabled = true
                hfSpinner.stopAnimation(nil)
            }
        }
        do {
            let model = try await services.huggingFaceResolver.resolve(urlString: trimmed)
            guard hfInspectGeneration == generation, !Task.isCancelled else { return }
            showResolved(model)
        } catch is CancellationError {
            return
        } catch {
            guard hfInspectGeneration == generation, !Task.isCancelled else { return }
            let localized = error as? LocalizedError
            showHFError(message: localized?.errorDescription ?? error.localizedDescription,
                        suggestion: localized?.recoverySuggestion)
        }
    }

    private func showHFError(message: String, suggestion: String?) {
        hfErrorLabel.stringValue = [message, suggestion].compactMap { $0 }.joined(separator: "\n")
        hfErrorLabel.setAccessibilityLabel(hfErrorLabel.stringValue)
        hfErrorLabel.isHidden = false
        UI.announce(message, from: window)
    }

    private func showResolved(_ model: ResolvedHuggingFaceModel) {
        resolvedModel = model
        hfNameValue.stringValue = "\(model.displayName) (\(model.id))"
        hfRepoValue.stringValue = model.repoID
        hfRevisionValue.stringValue = model.revision
        hfSampleRateValue.stringValue = "\(Int(model.sampleRate)) Hz"
        hfPhonemeValue.stringValue = model.phonemeType
        hfSizeValue.stringValue = model.sizeBytes.map(CuratedVoiceCatalog.formattedSize) ?? "Unknown until download"
        hfSourceValue.stringValue = model.sourceURL.absoluteString
        hfLicenseValue.stringValue = model.licenseDetails.isEmpty || model.licenseDetails == model.licenseName
            ? model.licenseName
            : "\(model.licenseName). \(model.licenseDetails)"
        hfLineageValue.stringValue = model.lineageSummary ?? "Not stated in the model card. Review the source page before use."
        hfWarningsLabel.stringValue = model.warnings.map { "• \($0)" }.joined(separator: "\n")
        hfWarningsBox.isHidden = model.warnings.isEmpty
        hfAcknowledgeCheckbox.state = .off
        hfResultCard.isHidden = false
        refreshHFControls()
        UI.announce("Found \(model.displayName). License: \(model.licenseName).", from: window)
    }

    @objc public func hfAcknowledgmentChanged() { refreshHFControls() }

    /// Downloads the resolved voice. Refused by `VoiceManager` unless the per-link checkbox is ticked.
    @objc public func downloadResolvedModel() {
        guard let model = resolvedModel else { return }
        services.voiceManager.downloadVoice(
            model.toCatalogEntry(),
            acknowledgedSourceAndLicense: hfAcknowledgeCheckbox.state == .on,
            provenance: model.toProvenance()
        )
        refreshHFControls()
    }

    @objc public func cancelResolvedDownload() {
        guard let model = resolvedModel else { return }
        services.voiceManager.cancelDownload(voiceID: model.id)
        refreshHFControls()
    }

    @objc public func retryResolvedDownload() {
        guard let model = resolvedModel else { return }
        services.voiceManager.retryDownload(
            model.toCatalogEntry(),
            acknowledgedSourceAndLicense: hfAcknowledgeCheckbox.state == .on,
            provenance: model.toProvenance()
        )
        refreshHFControls()
    }

    private func refreshHFControls() {
        guard let model = resolvedModel else {
            hfDownloadButton.title = "Download & Install"
            hfDownloadButton.isEnabled = false
            return
        }
        let state = installStates[model.id] ?? .notInstalled
        let ticked = hfAcknowledgeCheckbox.state == .on
        hfProgressIndicator.isHidden = true
        hfProgressLabel.isHidden = true
        hfCancelButton.isHidden = true
        hfRetryButton.isHidden = true
        hfDownloadButton.title = "Download & Install"
        hfInstallStatusLabel.textColor = .secondaryLabelColor
        switch state {
        case .notInstalled:
            hfDownloadButton.isEnabled = ticked
            hfInstallStatusLabel.stringValue = ticked ? "" : "Review the source and license, then tick the acknowledgment to enable Download."
        case let .downloading(progress, received, total):
            hfDownloadButton.isEnabled = false
            hfProgressIndicator.isHidden = false
            hfProgressIndicator.isIndeterminate = false
            hfProgressIndicator.doubleValue = progress * 100
            hfProgressLabel.isHidden = false
            hfProgressLabel.stringValue = "\(Int((progress * 100).rounded()))% · \(CuratedVoiceCatalog.formattedSize(received)) of "
                + CuratedVoiceCatalog.formattedSize(total)
            hfCancelButton.isHidden = false
            hfInstallStatusLabel.stringValue = "Downloading…"
        case .verifying:
            hfDownloadButton.isEnabled = false
            hfProgressIndicator.isHidden = false
            hfProgressIndicator.isIndeterminate = true
            hfProgressLabel.isHidden = false
            hfProgressLabel.stringValue = "Verifying…"
            hfCancelButton.isHidden = false
            hfInstallStatusLabel.stringValue = "Verifying…"
        case let .installed(modelURL, isLinkedExternal):
            let saved = services.voiceManager.provenance(for: model.id)
            let exactMatch = !isLinkedExternal
                && saved?.repoID == model.repoID
                && saved?.revision == model.revision
                && saved?.modelURL == model.modelURL.absoluteString
            if exactMatch {
                hfDownloadButton.isEnabled = false
                hfInstallStatusLabel.stringValue = "Installed (this exact source and revision). Choose it from the Voice menu in the main window."
                hfInstallStatusLabel.textColor = .systemGreen
            } else if isLinkedExternal {
                hfDownloadButton.isEnabled = false
                hfInstallStatusLabel.stringValue = "A different voice named '\(model.id)' is already linked at \(modelURL.lastPathComponent). Unlink it in Local Files before installing this link."
                hfInstallStatusLabel.textColor = .systemOrange
            } else {
                hfDownloadButton.title = "Replace Existing"
                hfDownloadButton.isEnabled = ticked
                hfInstallStatusLabel.stringValue = "A different voice named '\(model.id)' is already installed at \(modelURL.lastPathComponent). Tick the acknowledgment to replace it with this source and revision."
                hfInstallStatusLabel.textColor = .systemOrange
            }
        case let .failed(message):
            hfDownloadButton.isEnabled = false
            hfRetryButton.isHidden = false
            hfRetryButton.isEnabled = ticked
            hfInstallStatusLabel.stringValue = message
            hfInstallStatusLabel.textColor = .systemRed
        }
        hfInstallStatusLabel.isHidden = hfInstallStatusLabel.stringValue.isEmpty
    }

    // MARK: Tab 2: Local files & manual setup

    private func makeLocalFilesTab() -> NSView {
        let pathHeader = UI.header("Managed models folder")
        let pathNote = UI.wrapping("Always outside LocalTTS.app. Downloads and imports go here.",
                                   font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
        modelsPathLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        modelsPathLabel.isSelectable = true
        modelsPathLabel.setAccessibilityIdentifier("modelsPathLabel")
        UI.configure(revealModelsFolderButton, title: "Reveal in Finder", symbol: "folder", id: "revealModelsFolderButton",
                     label: "Reveal models folder in Finder", target: self, action: #selector(revealModelsFolder))
        UI.configure(copyModelsPathButton, title: "Copy Path", symbol: "doc.on.doc", id: "copyModelsPathButton",
                     label: "Copy models folder path", target: self, action: #selector(copyModelsPath))
        let pathButtons = UI.hstack([revealModelsFolderButton, copyModelsPathButton])

        let manualHeader = UI.header("Manual setup")
        manualInstructionsLabel.isSelectable = true
        manualInstructionsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        manualInstructionsLabel.setAccessibilityIdentifier("manualInstructionsLabel")
        UI.configure(localBrowseEnglishButton, title: "Browse English Voices", symbol: "safari",
                     id: "localBrowseEnglishButton", label: "Browse English Piper voices on Hugging Face",
                     help: "Open the English folder of rhasspy/piper-voices in your browser.",
                     target: self, action: #selector(openPiperEnglishBrowse))
        UI.configure(localSearchHuggingFaceButton, title: "Search Hugging Face", symbol: "magnifyingglass",
                     id: "localSearchHuggingFaceButton", label: "Search Hugging Face for Piper models",
                     help: "Open Hugging Face model search for Piper voices in your browser.",
                     target: self, action: #selector(openHuggingFacePiperSearch))
        for button in [localBrowseEnglishButton, localSearchHuggingFaceButton] { button.controlSize = .small }
        let manualLinksRow = UI.hstack([localBrowseEnglishButton, localSearchHuggingFaceButton, UI.spacer()])

        UI.configure(selectExistingModelButton, title: "Select Existing Local Model…", symbol: "link",
                     id: "selectExistingModelButton", label: "Select Existing Local Model",
                     help: "Link a Piper .onnx file where it is. Nothing is copied or moved.",
                     target: self, action: #selector(presentLinkPanel))
        UI.configure(importModelButton, title: "Import (Copy) Local Model…", symbol: "square.and.arrow.down",
                     id: "importModelButton", label: "Import and Copy Local Model",
                     help: "Copy a Piper .onnx model (and its .onnx.json) into the managed folder. Originals are untouched.",
                     target: self, action: #selector(presentImportPanel))
        let localButtons = UI.hstack([selectExistingModelButton, importModelButton])
        localResultLabel.isSelectable = true
        localResultLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        localResultLabel.setAccessibilityIdentifier("localResultLabel")
        localResultLabel.isHidden = true

        let linkedHeader = UI.header("Linked external models")
        linkedModelsContainer.setAccessibilityIdentifier("linkedModelsContainer")

        let diagnosticsHeader = UI.header("Folder diagnostics")
        UI.configure(rescanDiagnosticsButton, title: "Rescan", symbol: "arrow.clockwise", id: "rescanDiagnosticsButton",
                     label: "Rescan models folder", target: self, action: #selector(rescanDiagnostics))
        let diagnosticsHeaderRow = UI.hstack([diagnosticsHeader, UI.spacer(), rescanDiagnosticsButton])
        diagnosticsContainer.setAccessibilityElement(true)
        diagnosticsContainer.setAccessibilityRole(.group)
        diagnosticsContainer.setAccessibilityIdentifier("diagnosticsContainer")
        diagnosticsContainer.setAccessibilityLabel("Folder diagnostics")

        let (scroll, stack) = UI.scrollingStack(spacing: 10, inset: 12)
        for view in [pathHeader, pathNote, modelsPathLabel, pathButtons, manualHeader, manualInstructionsLabel, manualLinksRow,
                     localButtons, localResultLabel, linkedHeader, linkedModelsContainer, diagnosticsHeaderRow, diagnosticsContainer] as [NSView] {
            UI.addFullWidth(view, to: stack)
        }
        stack.setCustomSpacing(18, after: pathButtons)
        stack.setCustomSpacing(18, after: localResultLabel)
        stack.setCustomSpacing(18, after: linkedModelsContainer)
        return scroll
    }

    /// Re-reads the managed folder path, manual instructions, linked models, and diagnostics.
    public func refreshLocalTab() {
        let directory = services.voiceManager.modelsDirectory
        modelsPathLabel.stringValue = directory.path
        modelsPathLabel.setAccessibilityLabel("Managed models folder: \(directory.path)")
        manualInstructionsLabel.stringValue = LocalModelImporter.manualFallbackInstructions(managedDirectory: directory)
        rebuildLinkedModels(services.settings.linkedModelPaths)
        rebuildDiagnostics(services.modelDiagnostics)
    }

    private func rebuildLinkedModels(_ paths: [String]) {
        for view in linkedModelsContainer.arrangedSubviews { view.removeFromSuperview() }
        if paths.isEmpty {
            UI.addFullWidth(UI.wrapping("No external models are linked.", font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                                        color: .secondaryLabelColor), to: linkedModelsContainer)
            return
        }
        for (index, path) in paths.enumerated() {
            let label = UI.wrapping(path, font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                                    selectable: true)
            let unlink = UI.button("Unlink", id: "unlinkModelButton.\(index)", label: "Unlink \(path)",
                                   help: "Stop using this model. The file itself is not touched.",
                                   target: self, action: #selector(unlinkClicked(_:)))
            unlink.tag = index
            UI.addFullWidth(UI.hstack([label, unlink]), to: linkedModelsContainer)
        }
    }

    @objc private func unlinkClicked(_ sender: NSButton) {
        let paths = services.settings.linkedModelPaths
        guard paths.indices.contains(sender.tag) else { return }
        unlinkModel(path: paths[sender.tag])
    }

    public func unlinkModel(path: String) {
        services.settings.removeLinkedModelPath(path)
        services.refreshModelsAndDiagnostics()
        showLocalResult("Unlinked \(path). The file was not touched.", isError: false)
    }

    private func rebuildDiagnostics(_ issues: [ModelDiagnosticIssue]) {
        displayedDiagnosticIssues = issues
        for view in diagnosticsContainer.arrangedSubviews { view.removeFromSuperview() }
        if issues.isEmpty {
            let clean = UI.label("No issues detected.", color: .secondaryLabelColor)
            clean.setAccessibilityIdentifier("diagnosticsCleanLabel")
            UI.addFullWidth(UI.hstack([UI.symbol("checkmark.circle.fill", color: .systemGreen), clean]), to: diagnosticsContainer)
            return
        }
        for issue in issues {
            let isError = issue.severity == .error
            let icon = UI.symbol(isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                                 color: isError ? .systemRed : .systemOrange)
            let title = UI.wrapping("\(issue.fileName): \(issue.title)", font: .boldSystemFont(ofSize: NSFont.smallSystemFontSize))
            let detail = UI.wrapping(issue.detail, font: .systemFont(ofSize: NSFont.smallSystemFontSize))
            let recovery = UI.wrapping(issue.recoverySuggestion, font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                                       color: .secondaryLabelColor)
            let text = UI.vstack([title, detail, recovery], spacing: 2)
            for view in text.arrangedSubviews { view.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true }
            let row = UI.hstack([icon, text])
            row.alignment = .top
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.group)
            row.setAccessibilityIdentifier("diagnostic.\(issue.id)")
            row.setAccessibilityLabel("\(isError ? "Error" : "Warning"): \(issue.fileName), \(issue.title). \(issue.detail) Suggested fix: \(issue.recoverySuggestion)")
            UI.addFullWidth(row, to: diagnosticsContainer)
        }
    }

    @objc public func rescanDiagnostics() {
        services.refreshModelsAndDiagnostics()
        refreshLocalTab()
        UI.announce(displayedDiagnosticIssues.isEmpty
            ? "No issues detected."
            : "\(displayedDiagnosticIssues.count) issues found.", from: window)
    }

    @objc public func revealModelsFolder() { UI.revealInFinder(services.voiceManager.modelsDirectory) }
    @objc public func copyModelsPath() {
        UI.copyToPasteboard(services.voiceManager.modelsDirectory.path)
        showLocalResult("Copied the models folder path.", isError: false)
    }

    private func onnxPanel(prompt: String, message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.message = message
        if let onnx = UTType(filenameExtension: "onnx") { panel.allowedContentTypes = [onnx] }
        return panel
    }

    private func run(_ panel: NSOpenPanel, then handler: @escaping (URL) -> Void) {
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            handler(url)
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    @objc public func presentLinkPanel() {
        selectTab(.localFiles)
        let panel = onnxPanel(prompt: "Link Model",
                              message: "Choose a Piper .onnx voice. Its .onnx.json must sit next to it. The file stays where it is.")
        run(panel) { [weak self] url in self?.linkLocalModel(at: url) }
    }

    @objc public func presentImportPanel() {
        selectTab(.localFiles)
        let panel = onnxPanel(prompt: "Import Model",
                              message: "Choose a Piper .onnx voice to copy into the managed folder. Your originals are not changed.")
        run(panel) { [weak self] url in self?.importLocalModel(at: url) }
    }

    /// Links an existing local model in place (no copy). Returns the result, or nil after showing an actionable error.
    @discardableResult
    public func linkLocalModel(at url: URL) -> ModelImportResult? {
        do {
            let result = try services.linkExistingLocalModel(at: url)
            refreshLocalTab()
            var message = "Linked “\(result.voiceID)” in place from \(result.installedModelURL.path). Nothing was copied."
            if !result.warnings.isEmpty { message += "\n" + result.warnings.map { "Warning: \($0)" }.joined(separator: "\n") }
            showLocalResult(message, isError: false, hasWarnings: !result.warnings.isEmpty)
            return result
        } catch {
            showLocalError(error)
            return nil
        }
    }

    /// Copies a local model into the managed folder (originals untouched). Returns the result, or nil after showing an error.
    @discardableResult
    public func importLocalModel(at url: URL) -> ModelImportResult? {
        do {
            let result = try services.importLocalModel(at: url)
            refreshLocalTab()
            var message = "Imported “\(result.voiceID)” into \(services.voiceManager.modelsDirectory.path). Your original files were not changed."
            if !result.warnings.isEmpty { message += "\n" + result.warnings.map { "Warning: \($0)" }.joined(separator: "\n") }
            showLocalResult(message, isError: false, hasWarnings: !result.warnings.isEmpty)
            return result
        } catch {
            showLocalError(error)
            return nil
        }
    }

    private func showLocalError(_ error: any Error) {
        let localized = error as? LocalizedError
        let message = [localized?.errorDescription ?? error.localizedDescription, localized?.recoverySuggestion]
            .compactMap { $0 }.joined(separator: "\n")
        showLocalResult(message, isError: true)
    }

    private func showLocalResult(_ message: String, isError: Bool, hasWarnings: Bool = false) {
        localResultLabel.stringValue = message
        localResultLabel.textColor = isError ? .systemRed : (hasWarnings ? .systemOrange : .labelColor)
        localResultLabel.setAccessibilityLabel(message)
        localResultLabel.isHidden = false
        UI.announce(message, from: window)
    }

    // MARK: Bindings

    private func bind() {
        services.voiceManager.$states.sink { [weak self] states in
            guard let self else { return }
            installStates = states
            refreshCatalogRows()
            refreshHFControls()
        }.store(in: &subscriptions)
        coordinator.$selectedVoiceID.sink { [weak self] id in
            guard let self else { return }
            selectedVoiceID = id
            refreshCatalogRows()
        }.store(in: &subscriptions)
        services.settings.$hasAcknowledgedSeparateModels.sink { [weak self] value in
            guard let self else { return }
            acknowledged = value
            catalogAcknowledgeCheckbox.state = value ? .on : .off
            refreshCatalogRows()
        }.store(in: &subscriptions)
        services.$modelDiagnostics.sink { [weak self] issues in self?.rebuildDiagnostics(issues) }.store(in: &subscriptions)
        services.settings.$linkedModelPaths.sink { [weak self] paths in self?.rebuildLinkedModels(paths) }.store(in: &subscriptions)
        services.settings.$customModelsDirectory.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshLocalTab() }
        }.store(in: &subscriptions)
        refreshLocalTab()
    }
}

// MARK: - Catalog row

/// One curated voice: identity, source, license, lineage, live install state, and its actions.
@MainActor
public final class CatalogVoiceRowView: NSView {
    public enum PrimaryRole { case download, cancel, retry, none }

    public let entry: CatalogVoiceEntry
    public let nameLabel = NSTextField(labelWithString: "")
    public let recommendedBadge = NSTextField(labelWithString: "Recommended")
    public let detailLabel = NSTextField(wrappingLabelWithString: "")
    public let sourceLabel = NSTextField(wrappingLabelWithString: "")
    public let licenseLabel = NSTextField(wrappingLabelWithString: "")
    public let lineageLabel = NSTextField(wrappingLabelWithString: "")
    public let attributionLabel = NSTextField(wrappingLabelWithString: "")
    public let stateLabel = NSTextField(labelWithString: "")
    public let errorLabel = NSTextField(wrappingLabelWithString: "")
    public let progressIndicator = NSProgressIndicator()
    public let progressLabel = NSTextField(labelWithString: "")
    public let previewButton = NSButton()
    public let downloadButton = NSButton()
    public let useButton = NSButton()
    public let removeButton = NSButton()
    public let sourceButton = NSButton()
    public private(set) var primaryRole: PrimaryRole = .download
    public private(set) var installState: VoiceInstallState = .notInstalled

    var onPreview: ((String) -> Void)?
    var onPrimary: ((String) -> Void)?
    var onUse: ((String) -> Void)?
    var onRemove: ((String) -> Void)?
    var onOpenSource: ((String) -> Void)?

    init(entry: CatalogVoiceEntry) {
        self.entry = entry
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(entry:)") }

    private func build() {
        let id = entry.id
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        nameLabel.stringValue = entry.displayName
        nameLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        recommendedBadge.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .semibold)
        recommendedBadge.textColor = .controlAccentColor
        recommendedBadge.isHidden = !entry.isDefaultRecommended
        stateLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        stateLabel.alignment = .right
        stateLabel.setAccessibilityIdentifier("catalogStateLabel.\(id)")
        let header = UI.hstack([nameLabel, recommendedBadge, UI.spacer(), stateLabel])

        detailLabel.stringValue = "\(entry.languageLabel) · \(entry.quality) · \(CuratedVoiceCatalog.formattedSize(entry.approximateSizeBytes))"
            + " · \(entry.styleSummary)"
        sourceLabel.stringValue = "Source: \(entry.sourceLabel)"
        licenseLabel.stringValue = "License: \(entry.licenseName). \(entry.licenseSummary)"
        lineageLabel.stringValue = "Lineage: \(entry.lineageSummary)"
        attributionLabel.stringValue = entry.attributionNote.map { "Attribution: \($0)" } ?? ""
        attributionLabel.isHidden = entry.attributionNote == nil
        for label in [detailLabel, sourceLabel, licenseLabel, lineageLabel, attributionLabel] {
            label.font = small
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        licenseLabel.setAccessibilityIdentifier("catalogLicenseLabel.\(id)")
        lineageLabel.setAccessibilityIdentifier("catalogLineageLabel.\(id)")
        sourceLabel.setAccessibilityIdentifier("catalogSourceLabel.\(id)")
        detailLabel.textColor = .secondaryLabelColor
        sourceLabel.textColor = .secondaryLabelColor
        errorLabel.font = small
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        errorLabel.setAccessibilityIdentifier("catalogErrorLabel.\(id)")

        progressIndicator.style = .bar
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 100
        progressIndicator.isIndeterminate = false
        progressIndicator.controlSize = .small
        progressIndicator.setAccessibilityIdentifier("catalogProgress.\(id)")
        progressIndicator.setAccessibilityLabel("\(entry.displayName) download progress")
        progressIndicator.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        progressLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        progressLabel.setAccessibilityIdentifier("catalogProgressLabel.\(id)")
        let progressRow = UI.hstack([progressIndicator, progressLabel])
        progressRow.isHidden = true
        progressRow.identifier = NSUserInterfaceItemIdentifier("progressRow")

        UI.configure(previewButton, title: "Online Sample", symbol: "speaker.wave.2", id: "catalogPreviewButton.\(id)",
                     label: "Play online sample of \(entry.displayName)", target: self, action: #selector(previewClicked))
        UI.configure(downloadButton, title: "Download", symbol: "arrow.down.circle", id: "catalogDownloadButton.\(id)",
                     label: "Download \(entry.displayName)", target: self, action: #selector(primaryClicked))
        UI.configure(useButton, title: "Use", id: "catalogUseButton.\(id)", label: "Use \(entry.displayName)",
                     target: self, action: #selector(useClicked))
        UI.configure(removeButton, title: "Remove", id: "catalogRemoveButton.\(id)", label: "Remove \(entry.displayName)",
                     target: self, action: #selector(removeClicked))
        UI.configure(sourceButton, title: "Source Page", symbol: "arrow.up.right.square", id: "catalogSourceButton.\(id)",
                     label: "Open Hugging Face source page for \(entry.displayName)",
                     help: "Open this voice's folder on Hugging Face in your browser.",
                     target: self, action: #selector(sourceClicked))
        for button in [previewButton, downloadButton, useButton, removeButton, sourceButton] { button.controlSize = .small }
        let actions = UI.hstack([previewButton, downloadButton, useButton, removeButton, sourceButton, UI.spacer()])

        let stack = UI.vstack([], spacing: 4)
        for view in [header, detailLabel, sourceLabel, licenseLabel, lineageLabel, attributionLabel, errorLabel,
                     progressRow, actions] as [NSView] {
            UI.addFullWidth(view, to: stack)
        }
        stack.setCustomSpacing(8, after: progressRow)
        stack.setCustomSpacing(8, after: errorLabel)
        let box = NSBox()
        UI.makeBanner(box, content: stack, tint: entry.isDefaultRecommended ? .controlAccentColor : .secondaryLabelColor,
                      id: "catalogRow.\(id)", label: "\(entry.displayName), \(entry.languageLabel). License: \(entry.licenseName).")
        UI.pin(box, in: self)
        setAccessibilityIdentifier("catalogRowView.\(id)")
    }

    private var progressRow: NSView? {
        progressIndicator.superview
    }

    func update(state: VoiceInstallState, isSelected: Bool, acknowledged: Bool) {
        installState = state
        errorLabel.isHidden = true
        progressRow?.isHidden = true
        let name = entry.displayName
        func setPreview(installed: Bool) {
            previewButton.title = installed ? "Preview" : "Online Sample"
            previewButton.setAccessibilityLabel(installed ? "Preview \(name) offline" : "Play online sample of \(name)")
            previewButton.isEnabled = installed || entry.sampleAudioURL != nil
        }
        func setPrimary(_ role: PrimaryRole, enabled: Bool = true) {
            primaryRole = role
            downloadButton.isHidden = role == .none
            downloadButton.isEnabled = enabled
            switch role {
            case .download:
                downloadButton.title = "Download"
                downloadButton.setAccessibilityLabel("Download \(name)")
            case .cancel:
                downloadButton.title = "Cancel"
                downloadButton.setAccessibilityLabel("Cancel downloading \(name)")
            case .retry:
                downloadButton.title = "Retry"
                downloadButton.setAccessibilityLabel("Retry downloading \(name)")
            case .none: break
            }
        }
        useButton.isHidden = true
        removeButton.isHidden = true
        stateLabel.textColor = .secondaryLabelColor

        switch state {
        case .notInstalled:
            stateLabel.stringValue = "Not installed"
            setPreview(installed: false)
            setPrimary(.download, enabled: acknowledged)
        case let .downloading(progress, received, total):
            let percent = Int((progress * 100).rounded())
            stateLabel.stringValue = "Downloading \(percent)%"
            stateLabel.textColor = .systemBlue
            progressRow?.isHidden = false
            progressIndicator.isIndeterminate = false
            progressIndicator.doubleValue = progress * 100
            progressLabel.stringValue = "\(percent)% · \(CuratedVoiceCatalog.formattedSize(received)) of \(CuratedVoiceCatalog.formattedSize(total))"
            setPreview(installed: false)
            setPrimary(.cancel)
        case .verifying:
            stateLabel.stringValue = "Verifying…"
            stateLabel.textColor = .systemBlue
            progressRow?.isHidden = false
            progressIndicator.isIndeterminate = true
            progressIndicator.startAnimation(nil)
            progressLabel.stringValue = "Verifying…"
            setPreview(installed: false)
            setPrimary(.cancel)
        case let .installed(_, isLinkedExternal):
            stateLabel.stringValue = (isLinkedExternal ? "Linked" : "Installed") + (isSelected ? " · In Use" : "")
            stateLabel.textColor = .systemGreen
            setPreview(installed: true)
            setPrimary(.none)
            useButton.isHidden = false
            useButton.isEnabled = !isSelected
            useButton.title = isSelected ? "In Use" : "Use"
            removeButton.isHidden = false
            removeButton.title = isLinkedExternal ? "Unlink" : "Remove"
            removeButton.setAccessibilityLabel(isLinkedExternal ? "Unlink \(name)" : "Remove \(name)")
        case let .failed(message):
            stateLabel.stringValue = "Failed"
            stateLabel.textColor = .systemRed
            errorLabel.stringValue = message
            errorLabel.isHidden = false
            setPreview(installed: false)
            setPrimary(.retry, enabled: acknowledged)
        }
        stateLabel.setAccessibilityLabel("\(name): \(stateLabel.stringValue)")
    }

    @objc private func previewClicked() { onPreview?(entry.id) }
    @objc private func primaryClicked() { onPrimary?(entry.id) }
    @objc private func useClicked() { onUse?(entry.id) }
    @objc private func removeClicked() { onRemove?(entry.id) }
    @objc private func sourceClicked() { onOpenSource?(entry.id) }
}
