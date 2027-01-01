// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Shared macOS 27 HIG layout metrics ensuring consistent alignment across all 4 Settings tabs.
private enum SettingsLayout {
    static let windowWidth: CGFloat = 600
    static let horizontalPadding: CGFloat = 24
    static let verticalPadding: CGFloat = 20
    static let labelColumnWidth: CGFloat = 155
    static let popupWidth: CGFloat = 320
    static let gridColumnSpacing: CGFloat = 12
    static let gridRowSpacing: CGFloat = 10

    static var contentWidth: CGFloat {
        windowWidth - (horizontalPadding * 2)
    }

    static var valueColumnWidth: CGFloat {
        contentWidth - labelColumnWidth - gridColumnSpacing
    }
}

/// Modeless native macOS Settings window (`⌘,`) hosting a 4-tab toolbar `NSTabViewController`:
/// 1. `General` (Appearance, Language, Startup Update Check, Reset Actions)
/// 2. `Game & Assets` (Multi-Directory Game Installations + Unified Local Data & Assets)
/// 3. `Output & MKV` (Default Audio/Subtitle/Codec + Run Flags + Main-Bar Destination Hint)
/// 4. `Video & Encoding` (Filters, Resolution, Precision, Encoder, CRF, Collapsible x265 Section)
///
/// Key invariants:
/// - ZERO 300ms typing debounce on `x265 params` — commits strictly on `textDidEndEditing`,
///   tab switch, `windowWillClose`, or explicit button click (`Reset to Preset Default`), with
///   smart dashes, smart quotes, spellcheck, text replacement, and Writing Tools disabled.
/// - Live 8-locale language switching across all 4 tabs without restart.
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public let store: MainStore
    internal let tabController: SettingsTabViewController

    public init(store: MainStore) {
        self.store = store
        self.tabController = SettingsTabViewController(store: store)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsLayout.windowWidth, height: 320),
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
        tabController.resizeWindowToFitSelectedTab(animated: false)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present() {
        window?.title = store.localization.gui("SETTINGS_TITLE")
        tabController.syncAllTabs()
        tabController.resizeWindowToFitSelectedTab(animated: false)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Re-applies localized strings across all 4 tabs and toolbar items.
    public func reapplyLocalization() {
        tabController.reapplyLocalization()
    }

    /// Commits any active field/text-view edits (e.g. `CRF`, `x265 params`)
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

// MARK: - Tab Protocol & Toolbar Tab Container

@MainActor
private protocol SettingsTabPane: NSViewController {
    var onPreferredSizeDidChange: (() -> Void)? { get set }
    func fittedContentHeight() -> CGFloat
    func syncFromStore()
    func reapplyLocalization()
    func flushPendingEdits()
    func cleanupObservers()
}

@MainActor
internal final class SettingsTabViewController: NSTabViewController {
    private let store: MainStore
    private let generalVC: GeneralSettingsViewController
    private let gameAssetsVC: GameAssetsSettingsViewController
    private let outputMKVVC: OutputMKVSettingsViewController
    private let videoEncodingVC: VideoEncodingSettingsViewController
    private var localeObserverID: UUID?
    private var previousSelectedTabIndex: Int?

    private var panes: [any SettingsTabPane] {
        [generalVC, gameAssetsVC, outputMKVVC, videoEncodingVC]
    }

    init(store: MainStore) {
        self.store = store
        self.generalVC = GeneralSettingsViewController(store: store)
        self.gameAssetsVC = GameAssetsSettingsViewController(store: store)
        self.outputMKVVC = OutputMKVSettingsViewController(store: store)
        self.videoEncodingVC = VideoEncodingSettingsViewController(store: store)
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

        for pane in panes {
            pane.onPreferredSizeDidChange = { [weak self, weak pane] in
                guard let self, let pane else { return }
                let selectedVC = self.tabViewItems.indices.contains(self.selectedTabViewItemIndex)
                    ? self.tabViewItems[self.selectedTabViewItemIndex].viewController
                    : nil
                if selectedVC === pane {
                    self.resizeWindowToFitSelectedTab(animated: self.view.window?.isVisible == true)
                }
            }
        }

        let generalItem = NSTabViewItem(viewController: generalVC)
        generalItem.identifier = "general"
        generalItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)

        let gameAssetsItem = NSTabViewItem(viewController: gameAssetsVC)
        gameAssetsItem.identifier = "gameAssets"
        gameAssetsItem.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: nil)

        let outputMKVItem = NSTabViewItem(viewController: outputMKVVC)
        outputMKVItem.identifier = "outputMKV"
        outputMKVItem.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: nil)

        let videoItem = NSTabViewItem(viewController: videoEncodingVC)
        videoItem.identifier = "videoEncoding"
        videoItem.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)

        addTabViewItem(generalItem)
        addTabViewItem(gameAssetsItem)
        addTabViewItem(outputMKVItem)
        addTabViewItem(videoItem)

        localeObserverID = store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
        }
        reapplyLocalization()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        resizeWindowToFitSelectedTab(animated: false)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        if let prevIdx = previousSelectedTabIndex, prevIdx < panes.count {
            panes[prevIdx].flushPendingEdits()
        }
        super.tabView(tabView, didSelect: tabViewItem)
        if let tabViewItem {
            previousSelectedTabIndex = tabViewItems.firstIndex(of: tabViewItem)
        }
        if let pane = tabViewItem?.viewController as? any SettingsTabPane {
            pane.syncFromStore()
        }
        resizeWindowToFitSelectedTab(animated: view.window?.isVisible == true)
    }

    func resizeWindowToFitSelectedTab(animated: Bool) {
        guard tabViewItems.indices.contains(selectedTabViewItemIndex),
              let pane = tabViewItems[selectedTabViewItemIndex].viewController as? any SettingsTabPane else {
            return
        }
        let targetHeight = max(180, ceil(pane.fittedContentHeight()))
        let targetSize = NSSize(width: SettingsLayout.windowWidth, height: targetHeight)
        pane.preferredContentSize = targetSize

        guard let window = view.window else { return }
        let currentContentSize = window.contentRect(forFrameRect: window.frame).size
        if abs(currentContentSize.width - targetSize.width) < 1,
           abs(currentContentSize.height - targetSize.height) < 1 {
            return
        }
        let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetSize))
        let topAnchoredOrigin = NSPoint(
            x: window.frame.origin.x,
            y: window.frame.maxY - newFrame.height
        )
        window.setFrame(NSRect(origin: topAnchoredOrigin, size: newFrame.size), display: true, animate: animated)
    }

    func syncAllTabs() {
        for pane in panes {
            pane.syncFromStore()
        }
    }

    func flushPendingEdits() {
        for pane in panes {
            pane.flushPendingEdits()
        }
    }

    func cleanupObservers() {
        if let localeObserverID {
            store.removeObserver(localeObserverID)
            self.localeObserverID = nil
        }
        for pane in panes {
            pane.cleanupObservers()
        }
    }

    func reapplyLocalization() {
        let loc = store.localization
        view.window?.title = loc.gui("SETTINGS_TITLE")

        let tabTitles = [
            loc.gui("MAC_SETTINGS_TAB_GENERAL"),
            loc.gui("MAC_SETTINGS_TAB_GAME_ASSETS"),
            loc.gui("MAC_SETTINGS_TAB_OUTPUT_MKV"),
            loc.gui("MAC_SETTINGS_TAB_VIDEO_ENCODING"),
        ]

        for (index, title) in tabTitles.enumerated() where index < tabViewItems.count {
            let item = tabViewItems[index]
            item.label = title
            item.image?.accessibilityDescription = title
            if let identifier = item.identifier as? String,
               let toolbarItem = view.window?.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == identifier }) {
                toolbarItem.label = title
                toolbarItem.paletteLabel = title
            }
        }

        for pane in panes {
            pane.reapplyLocalization()
        }
        resizeWindowToFitSelectedTab(animated: false)
    }
}

// MARK: - Tab 1: General

@MainActor
private final class GeneralSettingsViewController: NSViewController, SettingsTabPane {
    private let store: MainStore
    var onPreferredSizeDidChange: (() -> Void)?

    private let stack = NSStackView()
    private let appearanceLabel = makeFormLabel()
    private let appearancePopup = NSPopUpButton()
    private let languageLabel = makeFormLabel()
    private let languagePopup = NSPopUpButton()
    private let startupCheckButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let busyCaption = NSTextField(wrappingLabelWithString: "")
    private let resetWarningsButton = NSButton(title: "", target: nil, action: nil)
    private let resetDefaultsButton = NSButton(title: "", target: nil, action: nil)

    private var observerIDs: [UUID] = []

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: SettingsLayout.windowWidth, height: 240)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        configurePopup(appearancePopup)
        appearancePopup.addItems(withTitles: ["", "", ""])
        appearancePopup.target = self
        appearancePopup.action = #selector(appearanceChanged(_:))

        configurePopup(languagePopup)
        for locale in SupportedLocale.allCases {
            languagePopup.addItem(withTitle: locale.nativeDisplayName)
            languagePopup.lastItem?.representedObject = locale.rawValue
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))

        startupCheckButton.target = self
        startupCheckButton.action = #selector(startupCheckChanged(_:))

        busyCaption.font = .systemFont(ofSize: 11.5)
        busyCaption.textColor = .secondaryLabelColor
        busyCaption.preferredMaxLayoutWidth = SettingsLayout.contentWidth
        busyCaption.isHidden = true

        resetWarningsButton.bezelStyle = .push
        resetWarningsButton.target = self
        resetWarningsButton.action = #selector(resetWarningsPressed(_:))

        resetDefaultsButton.bezelStyle = .push
        resetDefaultsButton.target = self
        resetDefaultsButton.action = #selector(resetDefaultsPressed(_:))

        let grid = NSGridView(views: [
            [appearanceLabel, appearancePopup],
            [languageLabel, languagePopup],
            [NSGridCell.emptyContentView, startupCheckButton],
        ])
        configureFormGrid(grid)
        grid.row(at: 2).rowAlignment = .none
        grid.row(at: 2).yPlacement = .center
        grid.row(at: 2).topPadding = 2

        let sep = makeSeparator()
        let footerRow = NSStackView(views: [resetWarningsButton, makeFlexibleSpacer(), resetDefaultsButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.detachesHiddenViews = true
        stack.addArrangedSubview(grid)
        stack.addArrangedSubview(sep)
        stack.addArrangedSubview(busyCaption)
        stack.addArrangedSubview(footerRow)
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsLayout.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsLayout.horizontalPadding),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsLayout.verticalPadding),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeRunState { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func fittedContentHeight() -> CGFloat {
        _ = view
        view.setFrameSize(NSSize(width: SettingsLayout.windowWidth, height: max(view.frame.height, 200)))
        view.layoutSubtreeIfNeeded()
        return stack.fittingSize.height + (SettingsLayout.verticalPadding * 2)
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization

        appearanceLabel.stringValue = formLabelText(loc.gui("MAC_SETTINGS_APPEARANCE"))
        let selectedAppearance = appearancePopup.indexOfSelectedItem
        appearancePopup.item(at: 0)?.title = loc.gui("MAC_SETTINGS_APPEARANCE_SYSTEM")
        appearancePopup.item(at: 1)?.title = loc.gui("MAC_SETTINGS_APPEARANCE_LIGHT")
        appearancePopup.item(at: 2)?.title = loc.gui("MAC_SETTINGS_APPEARANCE_DARK")
        if selectedAppearance >= 0 {
            appearancePopup.selectItem(at: selectedAppearance)
        }

        languageLabel.stringValue = formLabelText(loc.gui("DISPLAY_LANGUAGE"))
        startupCheckButton.title = loc.gui("CHECK_FOR_UPDATES_ON_STARTUP")
        busyCaption.stringValue = loc.gui("MAC_SETTINGS_BATCH_RUNNING_NOTICE")
        resetWarningsButton.title = loc.gui("MAC_SETTINGS_RESET_WARNINGS")
        resetDefaultsButton.title = loc.gui("MAC_SETTINGS_RESTORE_DEFAULTS")
        resetDefaultsButton.toolTip = loc.gui("RESET_TO_DEFAULTS_TIP")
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

        let wasBusyHidden = busyCaption.isHidden
        busyCaption.isHidden = !store.isBusy
        if wasBusyHidden != busyCaption.isHidden {
            onPreferredSizeDidChange?()
        }
    }

    func flushPendingEdits() {}

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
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

// MARK: - Tab 2: Game & Assets

@MainActor
private final class GameAssetsSettingsViewController: NSViewController,
    SettingsTabPane,
    NSTableViewDataSource,
    NSTableViewDelegate
{
    private static let installCellID = NSUserInterfaceItemIdentifier("CharlotteGameInstallCell")

    private let store: MainStore
    var onPreferredSizeDidChange: (() -> Void)?

    private let stack = NSStackView()

    // Section A: Game Installations
    private let gameSectionHeader = makeSectionHeader()
    private let installsScrollView = NSScrollView()
    private let installsTableView = NSTableView()
    private let emptyInstallsLabel = NSTextField(labelWithString: "")
    private let addFolderButton = NSButton(title: "", target: nil, action: nil)
    private let removeFolderButton = NSButton(title: "", target: nil, action: nil)
    private let refreshGamesButton = NSButton(title: "", target: nil, action: nil)

    // Section B: Local Data & Assets (unified Name Cards, Subtitles, Keys, Game Fonts, Cache)
    private let assetsSectionHeader = makeSectionHeader()
    private let cardsTitleLabel = makeFormLabel()
    private let cardsValueLabel = makeValueLabel()
    private let subtitlesTitleLabel = makeFormLabel()
    private let subtitlesValueLabel = makeValueLabel()
    private let keysTitleLabel = makeFormLabel()
    private let keysValueLabel = makeValueLabel()
    private let fontsTitleLabel = makeFormLabel()
    private let fontsValueLabel = makeValueLabel()
    private let cacheTitleLabel = makeFormLabel()
    private let cacheValueLabel = makeValueLabel()

    private let downloadCardsButton = NSButton(title: "", target: nil, action: nil)
    private let clearCacheButton = NSButton(title: "", target: nil, action: nil)
    private let revealDataButton = NSButton(title: "", target: nil, action: nil)

    private var installs: [DiscoveredGameInstall] = []
    private var lastCardStatus: CardAssetsStatus?
    private var lastDiskUsage: AssetDiskUsageSummary?
    private var observerIDs: [UUID] = []
    private var activeSheetControllers: [AnyObject] = []

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: SettingsLayout.windowWidth, height: 470)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        // Section A: Game Installations Table
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("install"))
        column.width = SettingsLayout.contentWidth - 4
        column.minWidth = 200
        column.resizingMask = .autoresizingMask
        installsTableView.addTableColumn(column)
        installsTableView.headerView = nil
        installsTableView.rowHeight = 30
        installsTableView.intercellSpacing = NSSize(width: 0, height: 2)
        installsTableView.usesAlternatingRowBackgroundColors = true
        installsTableView.style = .plain
        installsTableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        installsTableView.allowsMultipleSelection = false
        installsTableView.allowsEmptySelection = true
        installsTableView.dataSource = self
        installsTableView.delegate = self

        installsScrollView.translatesAutoresizingMaskIntoConstraints = false
        installsScrollView.hasVerticalScroller = true
        installsScrollView.autohidesScrollers = true
        installsScrollView.borderType = .bezelBorder
        installsScrollView.documentView = installsTableView

        emptyInstallsLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyInstallsLabel.font = .systemFont(ofSize: 12)
        emptyInstallsLabel.textColor = .secondaryLabelColor
        emptyInstallsLabel.alignment = .center
        emptyInstallsLabel.lineBreakMode = .byTruncatingTail
        installsScrollView.addSubview(emptyInstallsLabel)

        addFolderButton.bezelStyle = .push
        addFolderButton.target = self
        addFolderButton.action = #selector(addGameFoldersPressed(_:))

        removeFolderButton.bezelStyle = .push
        removeFolderButton.target = self
        removeFolderButton.action = #selector(removeSelectedGameFolderPressed(_:))
        removeFolderButton.isEnabled = false

        refreshGamesButton.bezelStyle = .push
        refreshGamesButton.target = self
        refreshGamesButton.action = #selector(refreshGamesPressed(_:))

        let gameActionsRow = NSStackView(views: [
            addFolderButton,
            removeFolderButton,
            makeFlexibleSpacer(),
            refreshGamesButton,
        ])
        gameActionsRow.orientation = .horizontal
        gameActionsRow.alignment = .centerY
        gameActionsRow.spacing = 8

        // Section B: Local Data & Assets Grid
        let assetsGrid = NSGridView(views: [
            [cardsTitleLabel, cardsValueLabel],
            [subtitlesTitleLabel, subtitlesValueLabel],
            [keysTitleLabel, keysValueLabel],
            [fontsTitleLabel, fontsValueLabel],
            [cacheTitleLabel, cacheValueLabel],
        ])
        configureFormGrid(assetsGrid)
        assetsGrid.rowSpacing = 8

        downloadCardsButton.bezelStyle = .push
        downloadCardsButton.target = self
        downloadCardsButton.action = #selector(downloadCardsPressed(_:))

        clearCacheButton.bezelStyle = .push
        clearCacheButton.target = self
        clearCacheButton.action = #selector(clearCachePressed(_:))
        clearCacheButton.isEnabled = false

        revealDataButton.bezelStyle = .push
        revealDataButton.target = self
        revealDataButton.action = #selector(revealAppSupportPressed(_:))

        let assetActionsRow = NSStackView(views: [
            downloadCardsButton,
            clearCacheButton,
            makeFlexibleSpacer(),
            revealDataButton,
        ])
        assetActionsRow.orientation = .horizontal
        assetActionsRow.alignment = .centerY
        assetActionsRow.spacing = 8

        let sep = makeSeparator()

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.addArrangedSubview(gameSectionHeader)
        stack.addArrangedSubview(installsScrollView)
        stack.addArrangedSubview(gameActionsRow)
        stack.addArrangedSubview(sep)
        stack.addArrangedSubview(assetsSectionHeader)
        stack.addArrangedSubview(assetsGrid)
        stack.addArrangedSubview(assetActionsRow)
        stack.setCustomSpacing(14, after: gameActionsRow)
        stack.setCustomSpacing(14, after: sep)
        stack.setCustomSpacing(14, after: assetsGrid)
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsLayout.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsLayout.horizontalPadding),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsLayout.verticalPadding),
            installsScrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            installsScrollView.heightAnchor.constraint(equalToConstant: 124),
            emptyInstallsLabel.centerXAnchor.constraint(equalTo: installsScrollView.centerXAnchor),
            emptyInstallsLabel.centerYAnchor.constraint(equalTo: installsScrollView.centerYAnchor),
            emptyInstallsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: installsScrollView.leadingAnchor, constant: 16),
            emptyInstallsLabel.trailingAnchor.constraint(lessThanOrEqualTo: installsScrollView.trailingAnchor, constant: -16),
            gameActionsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            assetsGrid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            assetActionsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        observerIDs.append(store.observeGameDiscovery { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func fittedContentHeight() -> CGFloat {
        _ = view
        view.setFrameSize(NSSize(width: SettingsLayout.windowWidth, height: max(view.frame.height, 400)))
        view.layoutSubtreeIfNeeded()
        return stack.fittingSize.height + (SettingsLayout.verticalPadding * 2)
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization

        gameSectionHeader.stringValue = loc.gui("MAC_GAME_SECTION_INSTALLATIONS")
        emptyInstallsLabel.stringValue = loc.gui("MAC_GAME_EMPTY_STATE")
        addFolderButton.title = loc.gui("MAC_GAME_ADD_FOLDER")
        removeFolderButton.title = loc.gui("MAC_GAME_REMOVE")
        refreshGamesButton.title = loc.gui("MAC_GAME_REFRESH")

        assetsSectionHeader.stringValue = loc.gui("MAC_ASSETS_SECTION_LOCAL_DATA")
        cardsTitleLabel.stringValue = formLabelText(loc.gui("MAC_ASSETS_NAME_CARDS"))
        subtitlesTitleLabel.stringValue = formLabelText(loc.gui("MAC_ASSETS_SUBTITLES"))
        keysTitleLabel.stringValue = formLabelText(loc.gui("MAC_ASSETS_KEY_DATABASE"))
        fontsTitleLabel.stringValue = formLabelText(loc.gui("MAC_ASSETS_GAME_FONTS"))
        cacheTitleLabel.stringValue = formLabelText(loc.gui("MAC_ASSETS_DOWNLOAD_CACHE"))

        downloadCardsButton.title = loc.gui("MAC_ASSETS_DOWNLOAD_VERIFY_CARDS")
        clearCacheButton.title = loc.gui("MAC_ASSETS_CLEAR_CACHE")
        revealDataButton.title = loc.gui("MAC_ASSETS_REVEAL_APP_SUPPORT")

        installsTableView.reloadData()
        renderAssetValues()
        refreshAssetSummary()
    }

    func syncFromStore() {
        guard isViewLoaded else { return }
        installs = store.discoveredGameInstalls
        emptyInstallsLabel.isHidden = !installs.isEmpty
        installsTableView.reloadData()
        updateRemoveButtonEnabledState()
        refreshAssetSummary()
    }

    func flushPendingEdits() {}

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    private func updateRemoveButtonEnabledState() {
        let row = installsTableView.selectedRow
        guard row >= 0, row < installs.count else {
            removeFolderButton.isEnabled = false
            return
        }
        removeFolderButton.isEnabled = store.isPersistedManualGameDirectory(installs[row].gameDirectory.path)
    }

    private func refreshAssetSummary() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let manager = self.store.assetManager else {
                self.lastCardStatus = nil
                self.lastDiskUsage = nil
                self.renderAssetValues()
                return
            }
            let status = await manager.verifyInstalledCards()
            let usage = await manager.diskUsageSummary()
            self.lastCardStatus = status
            self.lastDiskUsage = usage
            self.renderAssetValues()
        }
    }

    private func renderAssetValues() {
        guard isViewLoaded else { return }
        let loc = store.localization

        guard let manager = store.assetManager else {
            let unavailable = loc.gui("MAC_SETTINGS_ASSET_MANAGER_UNAVAILABLE")
            cardsValueLabel.stringValue = unavailable
            cardsValueLabel.textColor = .secondaryLabelColor
            subtitlesValueLabel.stringValue = loc.gui("MAC_ASSETS_NOT_DOWNLOADED")
            subtitlesValueLabel.textColor = .secondaryLabelColor
            keysValueLabel.stringValue = loc.gui("MAC_ASSETS_NOT_DOWNLOADED")
            keysValueLabel.textColor = .secondaryLabelColor
            renderFontsRow(fontsBytes: nil)
            cacheValueLabel.stringValue = loc.gui("MAC_ASSETS_CACHE_EMPTY")
            cacheValueLabel.textColor = .secondaryLabelColor
            clearCacheButton.isEnabled = false
            return
        }

        // 1. Animated Name Cards
        let status = lastCardStatus ?? .notInstalled
        switch status {
        case .notInstalled:
            cardsValueLabel.stringValue = loc.gui("MAC_ASSETS_CARDS_NOT_DOWNLOADED", values: [
                "cutscenes": String(manager.manifestSupportedCutsceneCount),
            ])
            cardsValueLabel.textColor = .secondaryLabelColor
        case .installed(_, let cutscenes, let files, let bytes):
            cardsValueLabel.stringValue = loc.gui("MAC_ASSETS_CARDS_INSTALLED", values: [
                "cutscenes": String(cutscenes),
                "files": String(files),
                "size": CharlotteFormatters.formatSize(bytes),
            ])
            cardsValueLabel.textColor = CharlotteTheme.success
        case .needsUpdate(_, _, let cutscenes, _, let bytes):
            cardsValueLabel.stringValue = loc.gui("MAC_ASSETS_CARDS_UPDATE_AVAILABLE", values: [
                "cutscenes": String(cutscenes),
                "size": CharlotteFormatters.formatSize(bytes),
            ])
            cardsValueLabel.textColor = CharlotteTheme.warning
        case .corrupted(let missing, let mismatched):
            cardsValueLabel.stringValue = loc.gui("MAC_ASSETS_CARDS_INCOMPLETE", values: [
                "missing": String(missing.count),
                "mismatched": String(mismatched.count),
            ])
            cardsValueLabel.textColor = CharlotteTheme.warning
        }

        let subsBytes = lastDiskUsage?.bytesByPack[.subtitles] ?? 0
        let keysBytes = lastDiskUsage?.bytesByPack[.keys] ?? 0
        let fontsBytes = lastDiskUsage?.bytesByPack[.fonts]
        let cacheBytes = lastDiskUsage?.bytesByPack[.downloadCache] ?? 0

        // 2. Subtitles
        if subsBytes > 0 {
            subtitlesValueLabel.stringValue = loc.gui("MAC_ASSETS_SUBTITLES_SYNCED", values: [
                "size": CharlotteFormatters.formatSize(subsBytes),
            ])
            subtitlesValueLabel.textColor = .labelColor
        } else {
            subtitlesValueLabel.stringValue = loc.gui("MAC_ASSETS_NOT_DOWNLOADED")
            subtitlesValueLabel.textColor = .secondaryLabelColor
        }

        // 3. Key Database
        if keysBytes > 0 {
            keysValueLabel.stringValue = loc.gui("MAC_ASSETS_KEYS_CACHED", values: [
                "size": CharlotteFormatters.formatSize(keysBytes),
            ])
            keysValueLabel.textColor = .labelColor
        } else {
            keysValueLabel.stringValue = loc.gui("MAC_ASSETS_NOT_DOWNLOADED")
            keysValueLabel.textColor = .secondaryLabelColor
        }

        // 4. Game Fonts (Single unified home combining CoreText validation + disk size)
        renderFontsRow(fontsBytes: fontsBytes)

        // 5. Download Cache
        if cacheBytes > 0 {
            cacheValueLabel.stringValue = loc.gui("MAC_ASSETS_CACHE_SIZE", values: [
                "size": CharlotteFormatters.formatSize(cacheBytes),
            ])
            cacheValueLabel.textColor = .labelColor
            clearCacheButton.isEnabled = true
        } else {
            cacheValueLabel.stringValue = loc.gui("MAC_ASSETS_CACHE_EMPTY")
            cacheValueLabel.textColor = .secondaryLabelColor
            clearCacheButton.isEnabled = false
        }
    }

    private func renderFontsRow(fontsBytes: Int64?) {
        let loc = store.localization
        let cachedFonts = store.fontManager.validatedCachedFonts()
        let missingKinds = GameFontKind.allCases.filter { cachedFonts[$0] == nil }

        if missingKinds.isEmpty {
            let effectiveBytes: Int64
            if let fontsBytes, fontsBytes > 0 {
                effectiveBytes = fontsBytes
            } else {
                effectiveBytes = cachedFonts.values.reduce(Int64(0)) { sum, url in
                    sum + CharlotteFileOps.diskUsageBytes(at: url)
                }
            }
            let fontNames = GameFontKind.allCases.map(\.fileName).joined(separator: ", ")
            fontsValueLabel.stringValue = loc.gui("MAC_ASSETS_FONTS_READY", values: [
                "fonts": fontNames,
                "size": CharlotteFormatters.formatSize(effectiveBytes),
            ])
            fontsValueLabel.textColor = CharlotteTheme.success
        } else {
            let missingNames = missingKinds.map(\.fileName).joined(separator: ", ")
            fontsValueLabel.stringValue = loc.gui("MAC_ASSETS_FONTS_MISSING", values: [
                "fonts": missingNames,
            ])
            fontsValueLabel.textColor = CharlotteTheme.warning
        }
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        installs.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < installs.count else { return nil }
        let install = installs[row]
        let cell: GameInstallRowCellView
        if let reused = tableView.makeView(withIdentifier: Self.installCellID, owner: self) as? GameInstallRowCellView {
            cell = reused
        } else {
            cell = GameInstallRowCellView()
            cell.identifier = Self.installCellID
        }

        let loc = store.localization
        let regionText = install.region == .cn ? loc.gui("MAC_GAME_REGION_CN") : loc.gui("MAC_GAME_REGION_GLOBAL")
        let sourceText = install.isManual ? loc.gui("MAC_GAME_SOURCE_MANUAL") : loc.gui("MAC_GAME_SOURCE_AUTO_SHORT")
        let canRemove = store.isPersistedManualGameDirectory(install.gameDirectory.path)
        let path = install.gameDirectory.path

        cell.configure(
            regionText: regionText,
            isCN: install.region == .cn,
            sourceText: sourceText,
            isManual: install.isManual,
            path: path,
            canRemove: canRemove,
            removeAccessibilityLabel: loc.gui("MAC_GAME_REMOVE")
        ) { [weak self] in
            self?.store.removeManualGameDirectory(path)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateRemoveButtonEnabledState()
    }

    // MARK: - Actions

    @objc private func addGameFoldersPressed(_ sender: Any?) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, !panel.urls.isEmpty else { return }
            let selectedURLs = panel.urls
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = self.store.addManualGameDirectories(selectedURLs)
                if !result.invalid.isEmpty, let hostWindow = self.view.window {
                    AlertPresenters.presentInvalidGameFoldersAlert(
                        on: hostWindow,
                        invalidURLs: result.invalid,
                        localization: self.store.localization
                    )
                }
            }
        }
    }

    @objc private func removeSelectedGameFolderPressed(_ sender: Any?) {
        let row = installsTableView.selectedRow
        guard row >= 0, row < installs.count else { return }
        let path = installs[row].gameDirectory.path
        guard store.isPersistedManualGameDirectory(path) else { return }
        store.removeManualGameDirectory(path)
    }

    @objc private func refreshGamesPressed(_ sender: Any?) {
        store.refreshGameDiscovery()
        refreshAssetSummary()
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
}

// MARK: - Game Installation Row Cell

@MainActor
private final class GameInstallRowCellView: NSTableCellView {
    private let regionPill = BadgePillView()
    private let sourcePill = BadgePillView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let removeButton = NSButton()
    private var onRemove: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func buildUI() {
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        pathLabel.textColor = .labelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.usesSingleLineMode = true
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.isBordered = false
        removeButton.bezelStyle = .inline
        removeButton.imagePosition = .imageOnly
        removeButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.target = self
        removeButton.action = #selector(removePressed(_:))
        removeButton.setContentHuggingPriority(.required, for: .horizontal)
        removeButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [regionPill, sourcePill, pathLabel, removeButton])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 6
        row.detachesHiddenViews = true
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            regionPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 48),
            removeButton.widthAnchor.constraint(equalToConstant: 20),
            removeButton.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    func configure(
        regionText: String,
        isCN: Bool,
        sourceText: String,
        isManual: Bool,
        path: String,
        canRemove: Bool,
        removeAccessibilityLabel: String,
        onRemove: @escaping () -> Void
    ) {
        regionPill.configure(
            text: regionText,
            tint: isCN ? CharlotteTheme.accent : .systemBlue
        )
        sourcePill.configure(
            text: sourceText,
            tint: isManual ? .systemGreen : .secondaryLabelColor
        )
        pathLabel.stringValue = path
        pathLabel.toolTip = path
        removeButton.isHidden = !canRemove
        removeButton.toolTip = removeAccessibilityLabel
        removeButton.image = NSImage(
            systemSymbolName: "trash",
            accessibilityDescription: removeAccessibilityLabel
        )
        self.onRemove = onRemove
    }

    @objc private func removePressed(_ sender: Any?) {
        onRemove?()
    }
}

@MainActor
private final class BadgePillView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var currentTint: NSColor = .secondaryLabelColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.alignment = .center
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTintColor()
    }

    func configure(text: String, tint: NSColor) {
        label.stringValue = text
        currentTint = tint
        applyTintColor()
    }

    private func applyTintColor() {
        label.textColor = currentTint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = CharlotteTheme.pillBackground(for: currentTint).cgColor
        }
    }
}

// MARK: - Tab 3: Output & MKV

@MainActor
private final class OutputMKVSettingsViewController: NSViewController, SettingsTabPane {
    private let store: MainStore
    var onPreferredSizeDidChange: (() -> Void)?

    private let stack = NSStackView()
    private let mkvSectionHeader = makeSectionHeader()
    private let defaultAudioLabel = makeFormLabel()
    private let audioPopup = NSPopUpButton()
    private let defaultSubtitleLabel = makeFormLabel()
    private let subtitlePopup = NSPopUpButton()
    private let audioCodecLabel = makeFormLabel()
    private let codecPopup = NSPopUpButton()

    private let runSectionHeader = makeSectionHeader()
    private let skipExistingButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let flatOutputButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let keepIntermediatesButton = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    private let destinationHintLabel = NSTextField(wrappingLabelWithString: "")
    private var observerIDs: [UUID] = []

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: SettingsLayout.windowWidth, height: 320)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        configurePopup(audioPopup)
        for audio in AudioLanguage.allCases {
            audioPopup.addItem(withTitle: audioDisplayName(audio))
        }
        audioPopup.target = self
        audioPopup.action = #selector(audioChanged(_:))

        configurePopup(subtitlePopup)
        for sub in SubtitleLanguage.allCases {
            subtitlePopup.addItem(withTitle: "\(sub.rawValue) · \(sub.nativeDisplayName)")
        }
        subtitlePopup.target = self
        subtitlePopup.action = #selector(subtitleChanged(_:))

        configurePopup(codecPopup)
        codecPopup.addItems(withTitles: ["", ""])
        codecPopup.target = self
        codecPopup.action = #selector(codecChanged(_:))

        skipExistingButton.target = self
        skipExistingButton.action = #selector(runFlagChanged(_:))
        flatOutputButton.target = self
        flatOutputButton.action = #selector(runFlagChanged(_:))
        keepIntermediatesButton.target = self
        keepIntermediatesButton.action = #selector(runFlagChanged(_:))

        let mkvGrid = NSGridView(views: [
            [defaultAudioLabel, audioPopup],
            [defaultSubtitleLabel, subtitlePopup],
            [audioCodecLabel, codecPopup],
        ])
        configureFormGrid(mkvGrid)

        let runChecksStack = NSStackView(views: [
            skipExistingButton,
            flatOutputButton,
            keepIntermediatesButton,
        ])
        runChecksStack.orientation = .vertical
        runChecksStack.alignment = .leading
        runChecksStack.spacing = 8

        let hintIcon = NSImageView()
        hintIcon.translatesAutoresizingMaskIntoConstraints = false
        hintIcon.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        hintIcon.contentTintColor = .secondaryLabelColor
        hintIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)

        destinationHintLabel.font = .systemFont(ofSize: 11.5)
        destinationHintLabel.textColor = .secondaryLabelColor
        destinationHintLabel.preferredMaxLayoutWidth = SettingsLayout.contentWidth - 24

        let hintRow = NSStackView(views: [hintIcon, destinationHintLabel])
        hintRow.orientation = .horizontal
        hintRow.alignment = .centerY
        hintRow.spacing = 6

        let sep1 = makeSeparator()
        let sep2 = makeSeparator()

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.addArrangedSubview(mkvSectionHeader)
        stack.addArrangedSubview(mkvGrid)
        stack.addArrangedSubview(sep1)
        stack.addArrangedSubview(runSectionHeader)
        stack.addArrangedSubview(runChecksStack)
        stack.addArrangedSubview(sep2)
        stack.addArrangedSubview(hintRow)
        stack.setCustomSpacing(14, after: mkvGrid)
        stack.setCustomSpacing(14, after: sep1)
        stack.setCustomSpacing(14, after: runChecksStack)
        stack.setCustomSpacing(12, after: sep2)
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsLayout.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsLayout.horizontalPadding),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsLayout.verticalPadding),
            mkvGrid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep2.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hintRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hintIcon.widthAnchor.constraint(equalToConstant: 14),
            hintIcon.heightAnchor.constraint(equalToConstant: 14),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func fittedContentHeight() -> CGFloat {
        _ = view
        view.setFrameSize(NSSize(width: SettingsLayout.windowWidth, height: max(view.frame.height, 260)))
        view.layoutSubtreeIfNeeded()
        return stack.fittingSize.height + (SettingsLayout.verticalPadding * 2)
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization

        mkvSectionHeader.stringValue = loc.gui("MKV_SECTION")
        defaultAudioLabel.stringValue = formLabelText(loc.gui("DEFAULT_AUDIO"))
        audioPopup.toolTip = loc.gui("DEFAULT_AUDIO_TIP")
        defaultSubtitleLabel.stringValue = formLabelText(loc.gui("DEFAULT_SUBTITLE"))
        subtitlePopup.toolTip = loc.gui("DEFAULT_SUBTITLE_TIP")
        audioCodecLabel.stringValue = formLabelText(loc.gui("AUDIO_CODEC"))
        codecPopup.toolTip = loc.gui("AUDIO_CODEC_TIP")

        let selectedCodec = codecPopup.indexOfSelectedItem
        codecPopup.item(at: 0)?.title = loc.gui("MAC_OUTPUT_CODEC_FLAC")
        codecPopup.item(at: 1)?.title = loc.gui("MAC_OUTPUT_CODEC_OPUS")
        if selectedCodec >= 0 {
            codecPopup.selectItem(at: selectedCodec)
        }

        runSectionHeader.stringValue = loc.gui("RUN_SECTION")
        skipExistingButton.title = loc.gui("SKIP_EXISTING")
        skipExistingButton.toolTip = loc.gui("SKIP_EXISTING_TIP")
        flatOutputButton.title = loc.gui("FLAT_OUTPUT")
        flatOutputButton.toolTip = loc.gui("FLAT_OUTPUT_TIP")
        keepIntermediatesButton.title = loc.gui("KEEP_INTERMEDIATES")
        keepIntermediatesButton.toolTip = loc.gui("KEEP_INTERMEDIATES_TIP")

        destinationHintLabel.stringValue = loc.gui("MAC_OUTPUT_DESTINATION_HINT")
    }

    func syncFromStore() {
        guard isViewLoaded else { return }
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
    }

    func flushPendingEdits() {}

    func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    private func audioDisplayName(_ lang: AudioLanguage) -> String {
        switch lang {
        case .ja: "ja · 日本語"
        case .en: "en · English"
        case .zh: "zh · 中文"
        case .ko: "ko · 한국어"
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
}

// MARK: - Tab 4: Video & Encoding (NO 300ms Debounce — Strict Focus/Close Commit!)

@MainActor
private final class VideoEncodingSettingsViewController: NSViewController,
    SettingsTabPane,
    NSTextFieldDelegate,
    NSTextViewDelegate
{
    private let store: MainStore
    var onPreferredSizeDidChange: (() -> Void)?

    private let stack = NSStackView()

    // Section 1: Video Processing
    private let videoSectionHeader = makeSectionHeader()
    private let restorationCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hardSubCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let effectCardsCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let resolutionLabel = makeFormLabel()
    private let resolutionPopup = NSPopUpButton()
    private let precisionLabel = makeFormLabel()
    private let precisionPopup = NSPopUpButton()
    private var precisionRow: NSGridRow?

    // Section 2: Encoding
    private let encodingSectionHeader = makeSectionHeader()
    private let encoderLabel = makeFormLabel()
    private let encoderPopup = NSPopUpButton()
    private let crfLabel = makeFormLabel()
    private let crfField = NSTextField()
    private let crfStepper = NSStepper()
    private let vtHintLabel = NSTextField(wrappingLabelWithString: "")
    private var vtHintRow: NSGridRow?

    // Dynamic Section 3: x265 Preset & Parameters (visible strictly when reencodes && libx265)
    private let x265SectionStack = NSStackView()
    private let presetLabel = makeFormLabel()
    private let presetPopup = NSPopUpButton()
    private let paramsTitleLabel = NSTextField(labelWithString: "")
    private let paramsScrollView = NSScrollView()
    private let paramsTextView = NSTextView()
    private let resetPresetParamsButton = NSButton(title: "", target: nil, action: nil)

    private var observerIDs: [UUID] = []
    private var isUpdatingControls = false

    init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: SettingsLayout.windowWidth, height: 360)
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

        configurePopup(resolutionPopup)
        resolutionPopup.addItems(withTitles: ["", "", ""])
        resolutionPopup.target = self
        resolutionPopup.action = #selector(resolutionChanged(_:))

        configurePopup(precisionPopup)
        precisionPopup.addItems(withTitles: ["", ""])
        precisionPopup.target = self
        precisionPopup.action = #selector(precisionChanged(_:))

        configurePopup(encoderPopup)
        encoderPopup.addItems(withTitles: ["", ""])
        encoderPopup.target = self
        encoderPopup.action = #selector(encoderChanged(_:))

        let crfFormatter = NumberFormatter()
        crfFormatter.numberStyle = .decimal
        crfFormatter.locale = Locale(identifier: "en_US_POSIX")
        crfFormatter.minimum = NSNumber(value: RunOptions.minCRF)
        crfFormatter.maximum = NSNumber(value: RunOptions.maxCRF)
        crfFormatter.minimumFractionDigits = 0
        crfFormatter.maximumFractionDigits = 2
        crfFormatter.usesGroupingSeparator = false

        crfField.translatesAutoresizingMaskIntoConstraints = false
        crfField.usesSingleLineMode = true
        crfField.lineBreakMode = .byTruncatingTail
        crfField.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        crfField.alignment = .right
        crfField.formatter = crfFormatter
        crfField.delegate = self

        crfStepper.minValue = RunOptions.minCRF
        crfStepper.maxValue = RunOptions.maxCRF
        crfStepper.increment = 0.5
        crfStepper.valueWraps = false
        crfStepper.target = self
        crfStepper.action = #selector(crfStepperChanged(_:))

        let crfRow = NSStackView(views: [crfField, crfStepper])
        crfRow.orientation = .horizontal
        crfRow.alignment = .centerY
        crfRow.spacing = 6

        vtHintLabel.font = .systemFont(ofSize: 11)
        vtHintLabel.textColor = .secondaryLabelColor
        vtHintLabel.preferredMaxLayoutWidth = SettingsLayout.valueColumnWidth

        configurePopup(presetPopup)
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

        paramsTitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        paramsTitleLabel.textColor = .labelColor

        resetPresetParamsButton.bezelStyle = .push
        resetPresetParamsButton.controlSize = .small
        resetPresetParamsButton.target = self
        resetPresetParamsButton.action = #selector(resetX265ParamsToPresetDefault(_:))

        // Assemble Section 1: Video
        let togglesStack = NSStackView(views: [
            restorationCheck,
            hardSubCheck,
            effectCardsCheck,
        ])
        togglesStack.orientation = .vertical
        togglesStack.alignment = .leading
        togglesStack.spacing = 8

        let videoGrid = NSGridView(views: [
            [resolutionLabel, resolutionPopup],
            [precisionLabel, precisionPopup],
        ])
        configureFormGrid(videoGrid)
        precisionRow = videoGrid.row(at: 1)

        // Assemble Section 2: Encoding
        let encodingGrid = NSGridView(views: [
            [encoderLabel, encoderPopup],
            [crfLabel, crfRow],
            [NSGridCell.emptyContentView, vtHintLabel],
        ])
        configureFormGrid(encodingGrid)
        encodingGrid.row(at: 1).rowAlignment = .none
        encodingGrid.row(at: 1).yPlacement = .center
        vtHintRow = encodingGrid.row(at: 2)
        vtHintRow?.rowAlignment = .none
        vtHintRow?.yPlacement = .top
        vtHintRow?.topPadding = 0

        // Assemble Dynamic Section 3: x265 Preset + Parameters
        let presetGrid = NSGridView(views: [
            [presetLabel, presetPopup],
        ])
        configureFormGrid(presetGrid)

        let paramsHeaderRow = NSStackView(views: [
            paramsTitleLabel,
            makeFlexibleSpacer(),
            resetPresetParamsButton,
        ])
        paramsHeaderRow.orientation = .horizontal
        paramsHeaderRow.alignment = .centerY
        paramsHeaderRow.spacing = 8

        x265SectionStack.translatesAutoresizingMaskIntoConstraints = false
        x265SectionStack.orientation = .vertical
        x265SectionStack.alignment = .leading
        x265SectionStack.spacing = 10
        x265SectionStack.detachesHiddenViews = true
        x265SectionStack.addArrangedSubview(presetGrid)
        x265SectionStack.addArrangedSubview(paramsHeaderRow)
        x265SectionStack.addArrangedSubview(paramsScrollView)

        let sep = makeSeparator()

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.addArrangedSubview(videoSectionHeader)
        stack.addArrangedSubview(togglesStack)
        stack.addArrangedSubview(videoGrid)
        stack.addArrangedSubview(sep)
        stack.addArrangedSubview(encodingSectionHeader)
        stack.addArrangedSubview(encodingGrid)
        stack.addArrangedSubview(x265SectionStack)
        stack.setCustomSpacing(12, after: togglesStack)
        stack.setCustomSpacing(14, after: videoGrid)
        stack.setCustomSpacing(14, after: sep)
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsLayout.horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsLayout.horizontalPadding),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsLayout.verticalPadding),
            videoGrid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor),
            encodingGrid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            crfField.widthAnchor.constraint(equalToConstant: 64),
            x265SectionStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            presetGrid.widthAnchor.constraint(equalTo: x265SectionStack.widthAnchor),
            paramsHeaderRow.widthAnchor.constraint(equalTo: x265SectionStack.widthAnchor),
            paramsScrollView.widthAnchor.constraint(equalTo: x265SectionStack.widthAnchor),
            paramsScrollView.heightAnchor.constraint(equalToConstant: 116),
        ])

        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        reapplyLocalization()
        syncFromStore()
    }

    func fittedContentHeight() -> CGFloat {
        _ = view
        view.setFrameSize(NSSize(width: SettingsLayout.windowWidth, height: max(view.frame.height, 300)))
        view.layoutSubtreeIfNeeded()
        return stack.fittingSize.height + (SettingsLayout.verticalPadding * 2)
    }

    func reapplyLocalization() {
        guard isViewLoaded else { return }
        let loc = store.localization

        videoSectionHeader.stringValue = loc.gui("VIDEO_SECTION")
        restorationCheck.title = loc.gui("APPLY_VAPOUR_SYNTH")
        restorationCheck.toolTip = loc.gui("APPLY_VAPOUR_SYNTH_TIP")
        hardSubCheck.title = loc.gui("HARD_SUB")
        hardSubCheck.toolTip = loc.gui("HARD_SUB_TIP")
        effectCardsCheck.title = loc.gui("EFFECT_CARDS")
        effectCardsCheck.toolTip = loc.gui("EFFECT_CARDS_TIP")

        resolutionLabel.stringValue = formLabelText(loc.gui("RESOLUTION"))
        resolutionPopup.toolTip = loc.gui("RESOLUTION_TIP")
        let selectedRes = resolutionPopup.indexOfSelectedItem
        resolutionPopup.item(at: 0)?.title = loc.gui("MAC_VIDEO_RES_1080P")
        resolutionPopup.item(at: 1)?.title = loc.gui("MAC_VIDEO_RES_1440P")
        resolutionPopup.item(at: 2)?.title = loc.gui("MAC_VIDEO_RES_2160P")
        if selectedRes >= 0 {
            resolutionPopup.selectItem(at: selectedRes)
        }

        precisionLabel.stringValue = formLabelText(loc.gui("MAC_VIDEO_UPSCALE_PRECISION"))
        let selectedPrec = precisionPopup.indexOfSelectedItem
        precisionPopup.item(at: 0)?.title = loc.gui("MAC_VIDEO_PRECISION_FP32")
        precisionPopup.item(at: 1)?.title = loc.gui("MAC_VIDEO_PRECISION_FP16")
        if selectedPrec >= 0 {
            precisionPopup.selectItem(at: selectedPrec)
        }

        encodingSectionHeader.stringValue = loc.gui("MAC_VIDEO_SECTION_ENCODING")
        encoderLabel.stringValue = formLabelText(loc.gui("MAC_VIDEO_ENCODER"))
        let selectedEnc = encoderPopup.indexOfSelectedItem
        encoderPopup.item(at: 0)?.title = loc.gui("MAC_VIDEO_ENCODER_X265")
        encoderPopup.item(at: 1)?.title = loc.gui("MAC_VIDEO_ENCODER_VIDEOTOOLBOX")
        if selectedEnc >= 0 {
            encoderPopup.selectItem(at: selectedEnc)
        }

        crfLabel.stringValue = formLabelText(loc.gui("CRF"))
        crfField.toolTip = loc.gui("CRF_TIP")
        vtHintLabel.stringValue = loc.gui("MAC_VIDEO_VT_CRF_HINT")

        presetLabel.stringValue = formLabelText(loc.gui("PRESET"))
        presetPopup.toolTip = loc.gui("PRESET_TIP")
        paramsTitleLabel.stringValue = loc.gui("MAC_VIDEO_X265_PARAMS_LABEL")
        paramsTextView.toolTip = loc.gui("X265_PARAMS_TIP")
        resetPresetParamsButton.title = loc.gui("MAC_VIDEO_RESET_PRESET_DEFAULT")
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
        let prevPrecisionHidden = precisionRow?.isHidden ?? false
        let prevVTHintHidden = vtHintRow?.isHidden ?? false
        let prevX265Hidden = x265SectionStack.isHidden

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
        precisionRow?.isHidden = !opts.upscales

        encoderPopup.selectItem(at: opts.encoderMode == .videoToolboxFast ? 1 : 0)
        encoderPopup.isEnabled = opts.reencodes

        crfField.isEnabled = opts.reencodes
        crfStepper.isEnabled = opts.reencodes

        let showVTHint = opts.reencodes && opts.encoderMode == .videoToolboxFast
        vtHintRow?.isHidden = !showVTHint

        // Exact upstream parity: x265 controls enabled & visible strictly when `reencodes && libx265`
        // (NOT by effectCards alone and collapsed cleanly when VideoToolbox or lossless is active).
        let showX265Section = opts.reencodes && opts.encoderMode == .libx265
        x265SectionStack.isHidden = !showX265Section
        presetPopup.isEnabled = showX265Section
        paramsTextView.isEditable = showX265Section
        paramsTextView.textColor = showX265Section ? .labelColor : .tertiaryLabelColor
        resetPresetParamsButton.isEnabled = showX265Section && opts.x265Params != nil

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

        if prevPrecisionHidden != (precisionRow?.isHidden ?? false)
            || prevVTHintHidden != (vtHintRow?.isHidden ?? false)
            || prevX265Hidden != x265SectionStack.isHidden {
            onPreferredSizeDidChange?()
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
            let clamped = min(max(parsed, RunOptions.minCRF), RunOptions.maxCRF)
            if clamped != store.settings.options.effectiveCRF {
                store.updateSettings { $0.options.effectiveCRF = clamped }
            } else {
                crfField.stringValue = RunOptions.formatCRF(clamped)
            }
        } else {
            crfField.stringValue = RunOptions.formatCRF(store.settings.options.effectiveCRF)
        }
    }

    private func commitX265ParamsText() {
        guard !isUpdatingControls else { return }
        let currentText = paramsTextView.string
        guard currentText != store.settings.options.x265ParamLines else { return }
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

private func formLabelText(_ text: String) -> String {
    "\(text):"
}

@MainActor
private func makeFormLabel(_ text: String = "") -> NSTextField {
    let lbl = NSTextField(labelWithString: text)
    lbl.font = .systemFont(ofSize: 12.5, weight: .regular)
    lbl.alignment = .right
    lbl.lineBreakMode = .byTruncatingTail
    return lbl
}

@MainActor
private func makeValueLabel(_ text: String = "") -> NSTextField {
    let lbl = NSTextField(wrappingLabelWithString: text)
    lbl.font = .systemFont(ofSize: 12.5, weight: .regular)
    lbl.textColor = .labelColor
    lbl.preferredMaxLayoutWidth = SettingsLayout.valueColumnWidth
    return lbl
}

@MainActor
private func makeSectionHeader(_ text: String = "") -> NSTextField {
    let lbl = NSTextField(labelWithString: text)
    lbl.font = .systemFont(ofSize: 11, weight: .semibold)
    lbl.textColor = .secondaryLabelColor
    return lbl
}

@MainActor
private func configureFormGrid(_ grid: NSGridView) {
    grid.translatesAutoresizingMaskIntoConstraints = false
    grid.columnSpacing = SettingsLayout.gridColumnSpacing
    grid.rowSpacing = SettingsLayout.gridRowSpacing
    grid.column(at: 0).width = SettingsLayout.labelColumnWidth
    grid.column(at: 0).xPlacement = .trailing
    grid.column(at: 1).xPlacement = .leading
    grid.rowAlignment = .firstBaseline
}

@MainActor
private func configurePopup(_ popup: NSPopUpButton) {
    popup.translatesAutoresizingMaskIntoConstraints = false
    popup.widthAnchor.constraint(equalToConstant: SettingsLayout.popupWidth).isActive = true
}

@MainActor
private func makeSeparator() -> NSBox {
    let box = NSBox()
    box.boxType = .separator
    box.translatesAutoresizingMaskIntoConstraints = false
    return box
}

@MainActor
private func makeFlexibleSpacer() -> NSView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.init(1), for: .horizontal)
    spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return spacer
}
