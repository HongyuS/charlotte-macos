// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Modeless native macOS Settings window (`⌘,`) hosting a toolbar-style `NSTabViewController`
/// (`General`, `Output & MKV`, `Video & x265`).
///
/// Key behavior invariants:
/// - Single unified `OutputDirectory` synchronized live with the main bottom Output/Run bar
/// - ZERO 300ms typing debounce on `x265 params` — commits strictly on `textDidEndEditing`,
///   `windowWillClose`, or explicit button click (`Reset to Preset Default`), with smart dashes,
///   smart quotes, spellcheck, text replacement, and Writing Tools explicitly disabled
/// - Live 8-locale language switching without restart
/// - Confirmed `Reset to Defaults…` resetting `RunOptions`, `CheckForUpdatesOnStartup`, and `Language`
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public let store: MainStore
    private let tabController: SettingsTabViewController

    public init(store: MainStore) {
        self.store = store
        self.tabController = SettingsTabViewController(store: store)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.toolbarStyle = .preference
        window.title = store.localization.gui("SETTINGS_TITLE")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentViewController = tabController
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present() {
        window?.title = store.localization.gui("SETTINGS_TITLE")
        tabController.syncAllTabs()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Commits any active field/text-view edits (e.g. `x265 params`, `CRF`, `OutputDirectory`)
    /// before closing or starting a batch run.
    public func flushPendingEdits() {
        tabController.flushPendingEdits()
    }

    public func cleanupObservers() {
        tabController.cleanupObservers()
    }

    public func windowWillClose(_ notification: Notification) {
        flushPendingEdits()
    }
}

// MARK: - Toolbar Tab Container

@MainActor
private final class SettingsTabViewController: NSTabViewController {
    private let store: MainStore
    private let generalVC: GeneralSettingsViewController
    private let outputVC: OutputSettingsViewController
    private let videoVC: VideoSettingsViewController
    private var localeObserverID: UUID?

    init(store: MainStore) {
        self.store = store
        self.generalVC = GeneralSettingsViewController(store: store)
        self.outputVC = OutputSettingsViewController(store: store)
        self.videoVC = VideoSettingsViewController(store: store)
        super.init(nibName: nil, bundle: nil)
        self.tabStyle = .toolbar
        self.transitionOptions = []
        self.canPropagateSelectedChildViewControllerTitle = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let generalItem = NSTabViewItem(viewController: generalVC)
        generalItem.identifier = "general"
        generalItem.label = "General"
        generalItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)

        let outputItem = NSTabViewItem(viewController: outputVC)
        outputItem.identifier = "output"
        outputItem.label = "Output & MKV"
        outputItem.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: nil)

        let videoItem = NSTabViewItem(viewController: videoVC)
        videoItem.identifier = "video"
        videoItem.label = "Video & x265"
        videoItem.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)

        addTabViewItem(generalItem)
        addTabViewItem(outputItem)
        addTabViewItem(videoItem)

        localeObserverID = store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
        }
        reapplyLocalization()
    }

    private var previousSelectedTabIndex: Int?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        // Flush ONLY the tab being navigated away from (and only if its view is loaded).
        if let prevIdx = previousSelectedTabIndex, prevIdx < tabViewItems.count {
            flushTab(at: prevIdx)
        }
        super.tabView(tabView, didSelect: tabViewItem)
        if let tabViewItem {
            previousSelectedTabIndex = tabViewItems.firstIndex(of: tabViewItem)
        }
        guard let window = view.window,
              let vc = tabViewItem?.viewController else { return }
        let targetContent = vc.preferredContentSize
        guard targetContent.width > 0, targetContent.height > 0 else { return }
        let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContent))
        let topAnchoredOrigin = NSPoint(
            x: window.frame.origin.x,
            y: window.frame.maxY - newFrame.height
        )
        window.setFrame(NSRect(origin: topAnchoredOrigin, size: newFrame.size), display: true, animate: true)
    }

    private func flushTab(at index: Int) {
        switch index {
        case 1: outputVC.flushPendingEdits()
        case 2: videoVC.flushPendingEdits()
        default: break
        }
    }

    func syncAllTabs() {
        generalVC.syncFromStore()
        outputVC.syncFromStore()
        videoVC.syncFromStore()
    }

    func flushPendingEdits() {
        outputVC.flushPendingEdits()
        videoVC.flushPendingEdits()
    }

    func cleanupObservers() {
        if let localeObserverID {
            store.removeObserver(localeObserverID)
            self.localeObserverID = nil
        }
        generalVC.cleanupObservers()
        outputVC.cleanupObservers()
        videoVC.cleanupObservers()
    }

    private func reapplyLocalization() {
        let loc = store.localization
        view.window?.title = loc.gui("SETTINGS_TITLE")
        if tabViewItems.count == 3 {
            tabViewItems[0].label = loc.gui("GENERAL_SECTION").capitalized
            tabViewItems[1].label = "\(loc.gui("OUTPUT")) & \(loc.gui("MKV_SECTION"))"
            tabViewItems[2].label = "\(loc.gui("VIDEO_SECTION").capitalized) & x265"
        }
        generalVC.reapplyLocalization()
        outputVC.reapplyLocalization()
        videoVC.reapplyLocalization()
    }
}

// MARK: - Tab 1: General

@MainActor
private final class GeneralSettingsViewController: NSViewController {
    private let store: MainStore
    private let appearancePopup = NSPopUpButton()
    private let languagePopup = NSPopUpButton()
    private let startupCheckButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let assetSummaryLabel = NSTextField(wrappingLabelWithString: "")
    private let downloadCardsButton = NSButton(title: "Download / Verify Name Cards…", target: nil, action: nil)
    private let clearCacheButton = NSButton(title: "Clear Download Cache", target: nil, action: nil)
    private let revealDataButton = NSButton(title: "Reveal App Support", target: nil, action: nil)
    private let resetWarningsButton = NSButton(title: "Reset Suppressed Warnings", target: nil, action: nil)
    private let resetDefaultsButton = NSButton(title: "", target: nil, action: nil)
    private let busyCaption = NSTextField(labelWithString: "")

    private var observerIDs: [UUID] = []
    private var activeSheetControllers: [AnyObject] = []

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 620, height: 470)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        appearancePopup.addItems(withTitles: ["System", "Light", "Dark"])
        appearancePopup.target = self
        appearancePopup.action = #selector(appearanceChanged(_:))

        for locale in SupportedLocale.allCases {
            languagePopup.addItem(withTitle: locale.nativeDisplayName)
            languagePopup.lastItem?.representedObject = locale.rawValue
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))

        startupCheckButton.target = self
        startupCheckButton.action = #selector(startupCheckChanged(_:))

        assetSummaryLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        assetSummaryLabel.textColor = .secondaryLabelColor

        downloadCardsButton.bezelStyle = .push
        downloadCardsButton.target = self
        downloadCardsButton.action = #selector(downloadCardsPressed(_:))

        clearCacheButton.bezelStyle = .push
        clearCacheButton.target = self
        clearCacheButton.action = #selector(clearCachePressed(_:))

        revealDataButton.bezelStyle = .push
        revealDataButton.target = self
        revealDataButton.action = #selector(revealAppSupportPressed(_:))

        resetWarningsButton.bezelStyle = .push
        resetWarningsButton.target = self
        resetWarningsButton.action = #selector(resetWarningsPressed(_:))

        resetDefaultsButton.bezelStyle = .push
        resetDefaultsButton.target = self
        resetDefaultsButton.action = #selector(resetDefaultsPressed(_:))

        busyCaption.font = .systemFont(ofSize: 11.5)
        busyCaption.textColor = .secondaryLabelColor
        busyCaption.isHidden = true

        let grid = NSGridView(views: [
            [makeFormLabel("Engine"), NSTextField(labelWithString: "Built-in Charlotte \(CharlotteVersion.current) (Apple Silicon Metal + MPSGraph)")],
            [makeFormLabel("Appearance"), appearancePopup],
            [makeFormLabel("Language"), languagePopup],
            [NSGridCell.emptyContentView, startupCheckButton],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 12
        grid.columnSpacing = 12

        let assetsHeader = NSTextField(labelWithString: "ON-DEMAND ASSETS (~/Library/Application Support/Charlotte)")
        assetsHeader.font = .systemFont(ofSize: 10.5, weight: .semibold)
        assetsHeader.textColor = .tertiaryLabelColor

        let assetActions = NSStackView(views: [downloadCardsButton, clearCacheButton, revealDataButton])
        assetActions.orientation = .horizontal
        assetActions.spacing = 8

        let footerActions = NSStackView(views: [resetWarningsButton, NSView(), resetDefaultsButton])
        footerActions.orientation = .horizontal
        footerActions.spacing = 8

        let sep1 = makeSep()
        let sep2 = makeSep()
        let stack = NSStackView(views: [
            grid,
            sep1,
            assetsHeader,
            assetSummaryLabel,
            assetActions,
            sep2,
            busyCaption,
            footerActions,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            sep1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerActions.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeRunState { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization
        startupCheckButton.title = loc.gui("CHECK_FOR_UPDATES_ON_STARTUP")
        resetDefaultsButton.title = loc.gui("RESET_TO_DEFAULTS")
        busyCaption.stringValue = "A batch is running; changes take effect on the next run."
    }

    func syncFromStore() {
        guard isViewLoaded else { return }
        switch store.appearance {
        case .system: appearancePopup.selectItem(at: 0)
        case .light: appearancePopup.selectItem(at: 1)
        case .dark: appearancePopup.selectItem(at: 2)
        }
        if let idx = SupportedLocale.allCases.firstIndex(of: store.settings.language) {
            languagePopup.selectItem(at: idx)
        }
        startupCheckButton.state = store.settings.checkForUpdatesOnStartup ? .on : .off
        resetWarningsButton.isEnabled = !store.settings.warnAboutMissingFonts
        busyCaption.isHidden = !store.isBusy
        refreshAssetSummary()
    }

    private func refreshAssetSummary() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let manager = self.store.assetManager else {
                self.assetSummaryLabel.stringValue = "Asset manager unavailable."
                return
            }
            let cardStatus = await manager.verifyInstalledCards()
            let usage = await manager.diskUsageSummary()
            let cardText: String
            switch cardStatus {
            case .notInstalled:
                cardText = "Not downloaded"
            case .installed(_, let count, let bytes):
                cardText = "Installed (\(count) files, \(CharlotteFormatters.formatSize(bytes)))"
            case .needsUpdate:
                cardText = "Update available"
            case .corrupted(let missing, let mismatched):
                cardText = "Incomplete (\(missing.count) missing, \(mismatched.count) mismatched)"
            }
            let subsBytes = usage.bytesByPack[.subtitles] ?? 0
            let keysBytes = usage.bytesByPack[.keys] ?? 0
            let fontsBytes = usage.bytesByPack[.fonts] ?? 0
            let cacheBytes = usage.bytesByPack[.downloadCache] ?? 0
            self.assetSummaryLabel.stringValue =
                "Name Cards: \(cardText)\nSubtitles: \(CharlotteFormatters.formatSize(subsBytes))  ·  Keys: \(CharlotteFormatters.formatSize(keysBytes))  ·  Fonts: \(CharlotteFormatters.formatSize(fontsBytes))  ·  Cache: \(CharlotteFormatters.formatSize(cacheBytes))"
        }
    }

    @objc private func appearanceChanged(_ sender: NSPopUpButton) {
        switch sender.indexOfSelectedItem {
        case 1: store.setAppearance(.light)
        case 2: store.setAppearance(.dark)
        default: store.setAppearance(.system)
        }
    }

    @objc private func languageChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < SupportedLocale.allCases.count else { return }
        store.setLanguage(SupportedLocale.allCases[idx])
    }

    @objc private func startupCheckChanged(_ sender: NSButton) {
        store.updateSettings { $0.checkForUpdatesOnStartup = (sender.state == .on) }
    }

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    @objc private func downloadCardsPressed(_ sender: Any?) {
        guard let manager = store.assetManager,
              let manifest = store.cardsManifest,
              let window = view.window else { return }
        var holder: AssetDownloadSheetController?
        let sheet = AssetDownloadSheetController(
            assetManager: manager,
            manifest: manifest,
            localization: store.localization,
            matchingStems: [],
            allowContinueWithoutCards: false
        ) { [weak self] _ in
            if let holder {
                self?.activeSheetControllers.removeAll { $0 === holder }
            }
            self?.refreshAssetSummary()
        }
        holder = sheet
        activeSheetControllers.append(sheet)
        sheet.present(asSheetOn: window, autoStart: false)
    }

    @objc private func clearCachePressed(_ sender: Any?) {
        guard let manager = store.assetManager else { return }
        Task { @MainActor [weak self] in
            try? await manager.clearDownloadCache()
            self?.refreshAssetSummary()
        }
    }

    @objc private func revealAppSupportPressed(_ sender: Any?) {
        try? FileManager.default.createDirectory(at: store.paths.dataDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(store.paths.dataDirectory)
    }

    @objc private func resetWarningsPressed(_ sender: Any?) {
        store.setWarnAboutMissingFonts(true)
    }

    @objc private func resetDefaultsPressed(_ sender: Any?) {
        guard let window = view.window else { return }
        AlertPresenters.confirmResetToDefaults(on: window, localization: store.localization) { [weak self] in
            self?.store.resetAllSettingsToDefaults()
        }
    }
}

// MARK: - Tab 2: Output & MKV

@MainActor
private final class OutputSettingsViewController: NSViewController, NSTextFieldDelegate {
    private let store: MainStore
    private let outputField = NSTextField()
    private let browseOutputButton = NSButton(title: "", target: nil, action: nil)
    private let audioPopup = NSPopUpButton()
    private let subtitlePopup = NSPopUpButton()
    private let codecPopup = NSPopUpButton()
    private let skipExistingButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let flatOutputButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let keepIntermediatesButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let gameInstallsLabel = NSTextField(wrappingLabelWithString: "")
    private let fontStatusLabel = NSTextField(labelWithString: "")
    private let chooseGameButton = NSButton(title: "Choose Game Folder…", target: nil, action: nil)
    private let refreshGameButton = NSButton(title: "Refresh", target: nil, action: nil)

    private var observerIDs: [UUID] = []
    private var activeSheetControllers: [AnyObject] = []

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 620, height: 470)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        outputField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        outputField.delegate = self

        browseOutputButton.bezelStyle = .push
        browseOutputButton.target = self
        browseOutputButton.action = #selector(browseOutput(_:))

        let outputRow = NSStackView(views: [outputField, browseOutputButton])
        outputRow.orientation = .horizontal
        outputRow.spacing = 8

        for audio in AudioLanguage.allCases {
            audioPopup.addItem(withTitle: audioDisplayName(audio))
        }
        audioPopup.target = self
        audioPopup.action = #selector(audioChanged(_:))

        for sub in SubtitleLanguage.allCases {
            subtitlePopup.addItem(withTitle: "\(sub.rawValue) · \(sub.nativeDisplayName)")
        }
        subtitlePopup.target = self
        subtitlePopup.action = #selector(subtitleChanged(_:))

        codecPopup.addItems(withTitles: ["FLAC (Lossless)", "Opus (256 kbps VBR)"])
        codecPopup.target = self
        codecPopup.action = #selector(codecChanged(_:))

        skipExistingButton.target = self
        skipExistingButton.action = #selector(runFlagChanged(_:))
        flatOutputButton.target = self
        flatOutputButton.action = #selector(runFlagChanged(_:))
        keepIntermediatesButton.target = self
        keepIntermediatesButton.action = #selector(runFlagChanged(_:))

        gameInstallsLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        gameInstallsLabel.textColor = .secondaryLabelColor
        fontStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)

        chooseGameButton.bezelStyle = .push
        chooseGameButton.target = self
        chooseGameButton.action = #selector(chooseGameFolder(_:))
        refreshGameButton.bezelStyle = .push
        refreshGameButton.target = self
        refreshGameButton.action = #selector(refreshGames(_:))

        let grid = NSGridView(views: [
            [makeFormLabel("Output Folder"), outputRow],
            [makeFormLabel("Default Audio"), audioPopup],
            [makeFormLabel("Default Subtitle"), subtitlePopup],
            [makeFormLabel("Audio Codec"), codecPopup],
            [NSGridCell.emptyContentView, skipExistingButton],
            [NSGridCell.emptyContentView, flatOutputButton],
            [NSGridCell.emptyContentView, keepIntermediatesButton],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 12

        let gameHeader = NSTextField(labelWithString: "GENSHIN IMPACT WINE DISCOVERY (CN + GLOBAL)")
        gameHeader.font = .systemFont(ofSize: 10.5, weight: .semibold)
        gameHeader.textColor = .tertiaryLabelColor

        let gameButtons = NSStackView(views: [chooseGameButton, refreshGameButton])
        gameButtons.orientation = .horizontal
        gameButtons.spacing = 8

        let sep = makeSep()
        let stack = NSStackView(views: [
            grid,
            sep,
            gameHeader,
            gameInstallsLabel,
            fontStatusLabel,
            gameButtons,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            outputField.widthAnchor.constraint(greaterThanOrEqualToConstant: 310),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeGameDiscovery { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization
        browseOutputButton.title = loc.gui("BROWSE")
        skipExistingButton.title = loc.gui("SKIP_EXISTING")
        skipExistingButton.toolTip = loc.gui("SKIP_EXISTING_TIP")
        flatOutputButton.title = loc.gui("FLAT_OUTPUT")
        flatOutputButton.toolTip = loc.gui("FLAT_OUTPUT_TIP")
        keepIntermediatesButton.title = loc.gui("KEEP_INTERMEDIATES")
        keepIntermediatesButton.toolTip = loc.gui("KEEP_INTERMEDIATES_TIP")
    }

    func flushPendingEdits() {
        guard isViewLoaded else { return }
        if outputField.stringValue != store.settings.outputDirectory {
            store.setOutputDirectory(outputField.stringValue)
        }
    }

    func syncFromStore() {
        guard isViewLoaded else { return }
        if outputField.currentEditor() == nil {
            outputField.stringValue = store.settings.outputDirectory
        }
        let opts = store.settings.options
        if let aIdx = AudioLanguage.allCases.firstIndex(of: opts.defaultAudio) {
            audioPopup.selectItem(at: aIdx)
        }
        if let sIdx = SubtitleLanguage.allCases.firstIndex(of: opts.defaultSubtitle) {
            subtitlePopup.selectItem(at: sIdx)
        }
        codecPopup.selectItem(at: opts.audioCodec == .flac ? 0 : 1)
        skipExistingButton.state = opts.skipExisting ? .on : .off
        flatOutputButton.state = opts.flatOutput ? .on : .off
        keepIntermediatesButton.state = opts.keepIntermediates ? .on : .off

        let installs = store.discoveredGameInstalls
        if installs.isEmpty {
            gameInstallsLabel.stringValue = "No Wine Genshin Impact installation detected yet."
        } else {
            gameInstallsLabel.stringValue = installs.map { install in
                "[\(install.region.rawValue.uppercased()) · \(install.source.rawValue)] \(install.gameDirectory.path)"
            }.joined(separator: "\n")
        }

        let cachedFonts = store.fontManager.validatedCachedFonts()
        let jpReady = cachedFonts[.jp] != nil ? "✓ SDK_JP_Web" : "✕ Missing"
        let scReady = cachedFonts[.sc] != nil ? "✓ SDK_SC_Web" : "✕ Missing"
        fontStatusLabel.stringValue = "Validated Game Fonts: ja-jp.ttf (\(jpReady)) · zh-cn.ttf (\(scReady))"
        fontStatusLabel.textColor = (cachedFonts.count == 2) ? CharlotteTheme.success : CharlotteTheme.warning
    }

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        flushPendingEdits()
    }

    private func audioDisplayName(_ lang: AudioLanguage) -> String {
        switch lang {
        case .ja: "ja · 日本語"
        case .en: "en · English"
        case .zh: "zh · 中文"
        case .ko: "ko · 한국어"
        }
    }

    @objc private func browseOutput(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = store.resolvedOutputDirectoryURL
        if let window = view.window {
            panel.beginSheetModal(for: window) { [weak self] resp in
                guard resp == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    self?.store.setOutputDirectory(url.path)
                }
            }
        }
    }

    @objc private func audioChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < AudioLanguage.allCases.count else { return }
        store.updateSettings { $0.options.defaultAudio = AudioLanguage.allCases[idx] }
    }

    @objc private func subtitleChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < SubtitleLanguage.allCases.count else { return }
        store.updateSettings { $0.options.defaultSubtitle = SubtitleLanguage.allCases[idx] }
    }

    @objc private func codecChanged(_ sender: NSPopUpButton) {
        let codec: AudioCodec = (sender.indexOfSelectedItem == 1) ? .opus : .flac
        store.updateSettings { $0.options.audioCodec = codec }
    }

    @objc private func runFlagChanged(_ sender: NSButton) {
        store.updateSettings { s in
            s.options.skipExisting = (skipExistingButton.state == .on)
            s.options.flatOutput = (flatOutputButton.state == .on)
            s.options.keepIntermediates = (keepIntermediatesButton.state == .on)
        }
    }

    @objc private func chooseGameFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let window = view.window {
            panel.beginSheetModal(for: window) { [weak self] resp in
                guard resp == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    self?.store.setExplicitGameDirectory(url)
                }
            }
        }
    }

    @objc private func refreshGames(_ sender: Any?) {
        store.refreshGameDiscovery()
    }
}

// MARK: - Tab 3: Video & x265 (NO 300ms Debounce — Strict Focus/Close Commit!)

@MainActor
private final class VideoSettingsViewController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let store: MainStore
    private let restorationCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hardSubCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let effectCardsCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let resolutionPopup = NSPopUpButton()
    private let precisionPopup = NSPopUpButton()
    private let encoderPopup = NSPopUpButton()
    private let crfField = NSTextField()
    private let crfStepper = NSStepper()
    private let presetPopup = NSPopUpButton()
    private let paramsScrollView = NSScrollView()
    private let paramsTextView = NSTextView()
    private let resetPresetParamsButton = NSButton(title: "Reset to Preset Default", target: nil, action: nil)
    private let fingerprintLabel = NSTextField(labelWithString: "")

    private var observerIDs: [UUID] = []
    private var isUpdatingControls = false

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 620, height: 550)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        restorationCheck.target = self
        restorationCheck.action = #selector(videoFlagChanged(_:))
        hardSubCheck.target = self
        hardSubCheck.action = #selector(videoFlagChanged(_:))
        effectCardsCheck.target = self
        effectCardsCheck.action = #selector(videoFlagChanged(_:))

        resolutionPopup.addItems(withTitles: ["1080p (Source)", "1440p (ArtCNN)", "2160p (ArtCNN 4K)"])
        resolutionPopup.target = self
        resolutionPopup.action = #selector(resolutionChanged(_:))

        precisionPopup.addItems(withTitles: ["FP32 (Bit-Exact Default)", "FP16 (Fast GPU)"])
        precisionPopup.target = self
        precisionPopup.action = #selector(precisionChanged(_:))

        encoderPopup.addItems(withTitles: ["libx265 10-bit (Default)", "VideoToolbox HEVC Main10 (Fast)"])
        encoderPopup.target = self
        encoderPopup.action = #selector(encoderChanged(_:))

        crfField.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        crfField.alignment = .right
        crfField.delegate = self
        crfField.widthAnchor.constraint(equalToConstant: 64).isActive = true

        crfStepper.minValue = RunOptions.minCRF
        crfStepper.maxValue = RunOptions.maxCRF
        crfStepper.increment = 0.5
        crfStepper.valueWraps = false
        crfStepper.target = self
        crfStepper.action = #selector(crfStepperChanged(_:))

        let crfRow = NSStackView(views: [crfField, crfStepper])
        crfRow.orientation = .horizontal
        crfRow.spacing = 6

        for preset in X265Preset.allCases {
            presetPopup.addItem(withTitle: preset.rawValue)
        }
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged(_:))

        // Disable all smart substitutions & Writing Tools so `--` never mutates into `—`,
        // and commit strictly on `textDidEndEditing` / button click / `windowWillClose` (no typing debounce).
        paramsTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        paramsTextView.isRichText = false
        paramsTextView.isAutomaticDashSubstitutionEnabled = false
        paramsTextView.isAutomaticQuoteSubstitutionEnabled = false
        paramsTextView.isAutomaticTextReplacementEnabled = false
        paramsTextView.isAutomaticSpellingCorrectionEnabled = false
        paramsTextView.isContinuousSpellCheckingEnabled = false
        paramsTextView.writingToolsBehavior = .none
        paramsTextView.textContainerInset = NSSize(width: 6, height: 6)
        paramsTextView.isVerticallyResizable = true
        paramsTextView.isHorizontallyResizable = false
        paramsTextView.autoresizingMask = [.width]
        paramsTextView.textContainer?.widthTracksTextView = true
        paramsTextView.delegate = self

        paramsScrollView.translatesAutoresizingMaskIntoConstraints = false
        paramsScrollView.hasVerticalScroller = true
        paramsScrollView.autohidesScrollers = true
        paramsScrollView.borderType = .bezelBorder
        paramsScrollView.documentView = paramsTextView

        resetPresetParamsButton.bezelStyle = .push
        resetPresetParamsButton.controlSize = .small
        resetPresetParamsButton.target = self
        resetPresetParamsButton.action = #selector(resetX265ParamsToPresetDefault(_:))

        fingerprintLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        fingerprintLabel.textColor = .tertiaryLabelColor
        fingerprintLabel.stringValue = "EncodeDefaults SHA-256: \(RunOptions.encodeDefaultsFingerprint)"

        let grid = NSGridView(views: [
            [NSGridCell.emptyContentView, restorationCheck],
            [NSGridCell.emptyContentView, hardSubCheck],
            [NSGridCell.emptyContentView, effectCardsCheck],
            [makeFormLabel("Resolution"), resolutionPopup],
            [makeFormLabel("Upscale Precision"), precisionPopup],
            [makeFormLabel("Video Encoder"), encoderPopup],
            [makeFormLabel("CRF"), crfRow],
            [makeFormLabel("Preset"), presetPopup],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 9
        grid.columnSpacing = 12

        let paramsHeaderRow = NSStackView(views: [
            makeFormLabel("x265 Parameters (one per line)"),
            NSView(),
            resetPresetParamsButton,
        ])
        paramsHeaderRow.orientation = .horizontal
        paramsHeaderRow.alignment = .centerY

        let sep = makeSep()
        let stack = NSStackView(views: [
            grid,
            sep,
            paramsHeaderRow,
            paramsScrollView,
            fingerprintLabel,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            paramsHeaderRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            paramsScrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            paramsScrollView.heightAnchor.constraint(equalToConstant: 120),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization
        restorationCheck.title = loc.gui("APPLY_VAPOUR_SYNTH")
        restorationCheck.toolTip = loc.gui("APPLY_VAPOUR_SYNTH_TIP")
        hardSubCheck.title = loc.gui("HARD_SUB")
        hardSubCheck.toolTip = loc.gui("HARD_SUB_TIP")
        effectCardsCheck.title = loc.gui("EFFECT_CARDS")
        effectCardsCheck.toolTip = loc.gui("EFFECT_CARDS_TIP")
        resolutionPopup.toolTip = loc.gui("RESOLUTION_TIP")
        crfField.toolTip = loc.gui("CRF_TIP")
        presetPopup.toolTip = loc.gui("PRESET_TIP")
        paramsTextView.toolTip = loc.gui("X265_PARAMS_TIP")
    }

    func flushPendingEdits() {
        guard isViewLoaded else { return }
        commitCRFText()
        commitX265ParamsText()
    }

    func syncFromStore() {
        guard isViewLoaded else { return }
        isUpdatingControls = true
        defer { isUpdatingControls = false }

        let opts = store.settings.options
        restorationCheck.state = opts.applyRestoration ? .on : .off
        hardSubCheck.state = opts.hardSub ? .on : .off
        effectCardsCheck.state = opts.effectCards ? .on : .off

        switch opts.upscaleHeight {
        case 1440: resolutionPopup.selectItem(at: 1)
        case 2160: resolutionPopup.selectItem(at: 2)
        default: resolutionPopup.selectItem(at: 0)
        }
        precisionPopup.selectItem(at: opts.upscalePrecision == .fp16 ? 1 : 0)
        precisionPopup.isEnabled = opts.upscales

        encoderPopup.selectItem(at: opts.encoderMode == .videoToolboxFast ? 1 : 0)
        encoderPopup.isEnabled = opts.reencodes

        // Exact upstream parity: x265 controls enabled strictly when `reencodes == true` (NOT by effectCards alone).
        let x265Enabled = opts.reencodes && opts.encoderMode == .libx265
        crfField.isEnabled = opts.reencodes
        crfStepper.isEnabled = opts.reencodes
        presetPopup.isEnabled = x265Enabled
        paramsTextView.isEditable = x265Enabled
        paramsTextView.textColor = x265Enabled ? .labelColor : .tertiaryLabelColor
        resetPresetParamsButton.isEnabled = x265Enabled && opts.x265Params != nil

        if crfField.currentEditor() == nil {
            crfField.stringValue = RunOptions.formatCRF(opts.effectiveCRF)
        }
        crfStepper.doubleValue = opts.effectiveCRF

        if let pIdx = X265Preset.allCases.firstIndex(of: opts.effectivePreset) {
            presetPopup.selectItem(at: pIdx)
        }

        // Only overwrite paramsTextView when it is NOT first responder (no typing clobber!).
        if view.window?.firstResponder !== paramsTextView {
            paramsTextView.string = opts.x265ParamLines
        }
    }

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    // MARK: - Strict Commit Handlers (NO 300ms Debounce!)

    private func commitCRFText() {
        let trimmed = crfField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(trimmed), parsed.isFinite {
            store.updateSettings { $0.options.effectiveCRF = parsed }
        } else {
            crfField.stringValue = RunOptions.formatCRF(store.settings.options.effectiveCRF)
        }
    }

    private func commitX265ParamsText() {
        guard !isUpdatingControls else { return }
        let currentText = paramsTextView.string
        store.updateSettings { s in
            s.options.x265ParamLines = currentText
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitCRFText()
    }

    func textDidEndEditing(_ notification: Notification) {
        commitX265ParamsText()
    }

    // MARK: - Actions

    @objc private func videoFlagChanged(_ sender: NSButton) {
        store.updateSettings { s in
            s.options.applyRestoration = (restorationCheck.state == .on)
            s.options.hardSub = (hardSubCheck.state == .on)
            s.options.effectCards = (effectCardsCheck.state == .on)
        }
    }

    @objc private func resolutionChanged(_ sender: NSPopUpButton) {
        let height: Int?
        switch sender.indexOfSelectedItem {
        case 1: height = 1440
        case 2: height = 2160
        default: height = nil
        }
        store.updateSettings { $0.options.upscaleHeight = height }
    }

    @objc private func precisionChanged(_ sender: NSPopUpButton) {
        let precision: UpscalePrecision = (sender.indexOfSelectedItem == 1) ? .fp16 : .fp32
        store.updateSettings { $0.options.upscalePrecision = precision }
    }

    @objc private func encoderChanged(_ sender: NSPopUpButton) {
        let mode: EncoderMode = (sender.indexOfSelectedItem == 1) ? .videoToolboxFast : .libx265
        store.updateSettings { $0.options.encoderMode = mode }
    }

    @objc private func crfStepperChanged(_ sender: NSStepper) {
        store.updateSettings { $0.options.effectiveCRF = sender.doubleValue }
    }

    @objc private func presetChanged(_ sender: NSPopUpButton) {
        commitX265ParamsText()
        let idx = sender.indexOfSelectedItem
        guard idx >= 0, idx < X265Preset.allCases.count else { return }
        store.updateSettings { $0.options.effectivePreset = X265Preset.allCases[idx] }
    }

    @objc private func resetX265ParamsToPresetDefault(_ sender: Any?) {
        store.updateSettings { $0.options.x265Params = nil }
        paramsTextView.string = store.settings.options.x265ParamLines
    }
}

// MARK: - Shared Form Helpers

@MainActor
private func makeFormLabel(_ text: String) -> NSTextField {
    let lbl = NSTextField(labelWithString: "\(text):")
    lbl.font = .systemFont(ofSize: 12.5, weight: .regular)
    lbl.alignment = .right
    return lbl
}

@MainActor
private func makeSep() -> NSBox {
    let box = NSBox()
    box.boxType = .separator
    box.translatesAutoresizingMaskIntoConstraints = false
    return box
}
