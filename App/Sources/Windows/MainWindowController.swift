// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Window subclass forwarding file-URL drag sessions to the pass-through `DropHostView` overlay
/// while keeping `window.contentViewController = mainSplitViewController` intact for the AppKit responder chain.
@MainActor
private final class CharlotteMainWindow: NSWindow, NSDraggingDestination {
    weak var draggingHandler: (any NSDraggingDestination)?

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingHandler?.draggingEntered?(sender) ?? []
    }

    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingHandler?.draggingUpdated?(sender) ?? []
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) {
        draggingHandler?.draggingExited?(sender)
    }

    func draggingEnded(_ sender: any NSDraggingInfo) {
        draggingHandler?.draggingEnded?(sender)
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingHandler?.performDragOperation?(sender) ?? false
    }
}

/// Main desktop window controller implementing macOS 27 Apple HIG chrome:
/// - Unified Liquid Glass `NSToolbar` with `NSSearchToolbarItem`, `NSMenuToolbarItem`, `NSItemBadge`,
///   and `NSToolbarToggleInspectorItemIdentifier`
/// - Dynamic localized `window.subtitle`
/// - Window-level drag-and-drop overlay (`NSGlassEffectView` + concentric corner radius)
/// - Full responder-chain menu actions, `NSMenuItemValidation`, and `NSToolbarItemValidation`
@MainActor
public final class MainWindowController: NSWindowController,
    NSToolbarDelegate,
    NSToolbarItemValidation,
    NSSearchFieldDelegate,
    NSWindowDelegate,
    NSMenuItemValidation
{
    private enum ToolbarID {
        static let main = NSToolbar.Identifier("CharlotteMainToolbarV2")
        static let openFolder = NSToolbarItem.Identifier("charlotte.openFolder")
        static let loadFromGame = NSToolbarItem.Identifier("charlotte.loadFromGame")
        static let addFiles = NSToolbarItem.Identifier("charlotte.addFiles")
        static let search = NSToolbarItem.Identifier("charlotte.searchQueue")
        static let more = NSToolbarItem.Identifier("charlotte.moreActions")
        static let toggleLog = NSToolbarItem.Identifier("charlotte.toggleLog")
        static let settings = NSToolbarItem.Identifier("charlotte.settings")
        static let retryFailed = NSToolbarItem.Identifier("charlotte.retryFailed")
    }

    public let store: MainStore
    public let mainSplitViewController: MainSplitViewController
    private let dropHostView = DropHostView()

    public var onShowSettings: (() -> Void)?
    public var onShowSettingsTab: ((SettingsTab) -> Void)?
    public var onShowReleaseHistory: (() -> Void)?
    public var onShowAbout: (() -> Void)?
    public var onCheckForUpdates: (() -> Void)?

    private var toolbar: NSToolbar!
    private var openFolderItem: NSToolbarItem?
    private var loadFromGameItem: NSMenuToolbarItem?
    private var addFilesItem: NSToolbarItem?
    private var searchToolbarItem: NSSearchToolbarItem?
    private var moreToolbarItem: NSMenuToolbarItem?
    private var toggleLogItem: NSToolbarItem?
    private var settingsItem: NSToolbarItem?
    private var retryFailedItem: NSToolbarItem?

    private var observerIDs: [UUID] = []
    private var activeSheetControllers: [AnyObject] = []

    public init(store: MainStore) {
        self.store = store
        self.mainSplitViewController = MainSplitViewController(store: store)

        let defaultSize = NSSize(width: 1180, height: 800)
        let window = CharlotteMainWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Charlotte"
        window.titleVisibility = .visible
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .automatic
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 940, height: 540)
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        configureContentView(in: window, defaultSize: defaultSize)
        configureToolbar(on: window)
        wireChildCallbacks()
        bindStore()
        reapplyLocalization()
        updateWindowSubtitleAndToolbar()

        if !window.setFrameUsingName("CharlotteMainWindow") {
            if let visible = NSScreen.main?.visibleFrame.insetBy(dx: 24, dy: 24) {
                let clamped = NSSize(
                    width: min(defaultSize.width, visible.width),
                    height: min(defaultSize.height, visible.height)
                )
                window.setContentSize(clamped)
            }
            window.center()
        }
        window.setFrameAutosaveName("CharlotteMainWindow")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Setup

    private func configureContentView(in window: CharlotteMainWindow, defaultSize: NSSize) {
        // Assign contentViewController directly so AppKit's responder chain always flows
        // MainSplitViewController -> NSWindow -> MainWindowController and `.toggleInspector` never disables.
        window.contentViewController = mainSplitViewController
        window.setContentSize(defaultSize)

        dropHostView.translatesAutoresizingMaskIntoConstraints = false
        dropHostView.canAcceptDrop = { [weak self] in
            self?.store.canRunEngine ?? false
        }
        dropHostView.onDropURLs = { [weak self] urls in
            self?.store.addURLs(urls)
        }

        let hostContainer = mainSplitViewController.view
        if hostContainer !== mainSplitViewController.splitView {
            hostContainer.addSubview(dropHostView, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                dropHostView.leadingAnchor.constraint(equalTo: hostContainer.leadingAnchor),
                dropHostView.trailingAnchor.constraint(equalTo: hostContainer.trailingAnchor),
                dropHostView.topAnchor.constraint(equalTo: hostContainer.topAnchor),
                dropHostView.bottomAnchor.constraint(equalTo: hostContainer.bottomAnchor),
            ])
            dropHostView.ensureOverlayOnTop()
        }

        window.registerForDraggedTypes([.fileURL])
        window.draggingHandler = dropHostView
    }

    private func configureToolbar(on window: NSWindow) {
        toolbar = NSToolbar(identifier: ToolbarID.main)
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = true
        window.toolbar = toolbar
    }

    private func wireChildCallbacks() {
        let queueVC = mainSplitViewController.workspaceSplitViewController.queueViewController
        queueVC.onRequestManualKey = { [weak self] item in
            self?.presentManualKeySheet(for: item)
        }
        queueVC.onRequestRevealOutput = { [weak self] item in
            self?.revealOutput(for: item)
        }
        queueVC.onRequestOpenOutputFolder = { [weak self] in
            self?.openOutputFolder(nil)
        }
        queueVC.onRequestOpenFolder = { [weak self] in
            self?.openFolder(nil)
        }
        queueVC.onRequestAddFiles = { [weak self] in
            self?.addFiles(nil)
        }
        queueVC.onRequestLoadFromGame = { [weak self] anchorView in
            self?.presentLoadFromGameAction(from: anchorView)
        }

        let inspectorVC = mainSplitViewController.inspectorViewController
        inspectorVC.onRequestManualKey = { [weak self] item in
            self?.presentManualKeySheet(for: item)
        }
        inspectorVC.onRequestDownloadCards = { [weak self] in
            self?.presentCardAssetDownloadSheet(matchingStems: [], allowContinueWithoutCards: false) { _ in }
        }
        inspectorVC.onRequestRevealOutput = { [weak self] item in
            self?.revealOutput(for: item)
        }

        mainSplitViewController.outputRunBarAccessoryController.onOpenVideoSettings = { [weak self] in
            if let onShowSettingsTab = self?.onShowSettingsTab {
                onShowSettingsTab(.videoEncoding)
            } else {
                self?.onShowSettings?()
            }
        }

        // Hook pre-run card assets (8-stem gated) and missing fonts alert into MainStore.
        store.onCardAssetsRequired = { [weak self] matchingStems in
            guard let self else { return .cancel }
            return await withCheckedContinuation { continuation in
                self.presentCardAssetDownloadSheet(
                    matchingStems: matchingStems,
                    allowContinueWithoutCards: true
                ) { decision in
                    continuation.resume(returning: decision)
                }
            }
        }

        store.onMissingFontsWarning = { [weak self] missingFonts in
            guard let self, let window = self.window else { return true }
            return await AlertPresenters.presentMissingFontsAlert(
                on: window,
                missingFonts: missingFonts,
                store: self.store
            )
        }
    }

    private func bindStore() {
        observerIDs.append(store.observeQueue { [weak self] in
            self?.updateWindowSubtitleAndToolbar()
        })
        observerIDs.append(store.observeSelection { [weak self] in
            self?.updateWindowSubtitleAndToolbar()
        })
        observerIDs.append(store.observeRunState { [weak self] in
            self?.updateWindowSubtitleAndToolbar()
        })
        observerIDs.append(store.observeLog { [weak self] _ in
            self?.updateLogBadge()
        })
        observerIDs.append(store.observeLogClear { [weak self] in
            self?.updateLogBadge()
        })
        observerIDs.append(store.observeGameDiscovery { [weak self] in
            self?.rebuildLoadFromGameMenu()
        })
        observerIDs.append(store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
            self?.updateWindowSubtitleAndToolbar()
        })
    }

    public func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
        mainSplitViewController.cleanupObservers()
    }

    // MARK: - Localization & Live Status

    public func reapplyLocalization() {
        let loc = store.localization
        window?.title = "Charlotte"
        dropHostView.updateOverlayCopy(title: loc.gui("DROP_TITLE"), hint: loc.gui("DROP_HINT"))

        let openFolderTitle = loc.gui("OPEN_FOLDER")
        openFolderItem?.label = openFolderTitle
        openFolderItem?.paletteLabel = openFolderTitle
        openFolderItem?.toolTip = openFolderTitle
        openFolderItem?.image = NSImage(systemSymbolName: "folder", accessibilityDescription: openFolderTitle)

        let loadFromGameTitle = loc.gui("LOAD_FROM_GAME")
        loadFromGameItem?.label = loadFromGameTitle
        loadFromGameItem?.paletteLabel = loadFromGameTitle
        loadFromGameItem?.toolTip = loadFromGameTitle
        loadFromGameItem?.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: loadFromGameTitle)

        let addFilesTitle = loc.gui("ADD_FILES")
        addFilesItem?.label = addFilesTitle
        addFilesItem?.paletteLabel = addFilesTitle
        addFilesItem?.toolTip = addFilesTitle
        addFilesItem?.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: addFilesTitle)

        let filterLabel = loc.gui("MAC_TOOLBAR_FILTER_LABEL")
        searchToolbarItem?.label = filterLabel
        searchToolbarItem?.paletteLabel = filterLabel
        searchToolbarItem?.searchField.placeholderString = loc.gui("MAC_TOOLBAR_FILTER_PLACEHOLDER")

        let moreTitle = loc.gui("MORE_TIP")
        moreToolbarItem?.label = moreTitle
        moreToolbarItem?.paletteLabel = moreTitle
        moreToolbarItem?.toolTip = moreTitle
        moreToolbarItem?.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: moreTitle)

        let logTitle = loc.gui("LOG")
        toggleLogItem?.label = logTitle
        toggleLogItem?.paletteLabel = logTitle
        toggleLogItem?.toolTip = "\(logTitle) (⌥⌘L)"
        toggleLogItem?.image = NSImage(systemSymbolName: "rectangle.bottomthird.inset.filled", accessibilityDescription: logTitle)

        let settingsTitle = loc.gui("SETTINGS_TITLE")
        settingsItem?.label = settingsTitle
        settingsItem?.paletteLabel = settingsTitle
        settingsItem?.toolTip = loc.gui("SETTINGS_TIP")
        settingsItem?.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: settingsTitle)

        let retryTitle = loc.gui("RETRY_FAILED")
        retryFailedItem?.label = retryTitle
        retryFailedItem?.paletteLabel = retryTitle
        retryFailedItem?.toolTip = retryTitle
        retryFailedItem?.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: retryTitle)

        let inspectorTitle = loc.gui("MAC_TOOLBAR_INSPECTOR_LABEL")
        if let inspectorToolbarItem = toolbar?.items.first(where: { $0.itemIdentifier == .toggleInspector }) {
            inspectorToolbarItem.label = inspectorTitle
            inspectorToolbarItem.paletteLabel = inspectorTitle
            inspectorToolbarItem.toolTip = inspectorTitle
        }

        rebuildMoreMenu()
        rebuildLoadFromGameMenu()
    }

    private func updateWindowSubtitleAndToolbar() {
        guard let window else { return }
        let loc = store.localization
        let total = store.allItems.count
        let checked = store.checkedItems.count

        if store.isRunningJobs {
            let current = min(store.activeRunCompletedJobs + 1, max(1, store.activeRunTotalJobs))
            let subtitleKey = (store.activity == .cracking)
                ? "MAC_WINDOW_SUBTITLE_RECOVERING"
                : "MAC_WINDOW_SUBTITLE_PROCESSING"
            window.subtitle = loc.gui(subtitleKey, values: [
                "current": String(current),
                "total": String(store.activeRunTotalJobs),
            ])
        } else if store.activity == .probing {
            window.subtitle = loc.gui("MAC_WINDOW_SUBTITLE_PROBING", values: [
                "total": String(total),
            ])
        } else if total == 0 {
            window.subtitle = ""
        } else if store.isFilterActive {
            window.subtitle = loc.gui("MAC_WINDOW_SUBTITLE_MATCHING", values: [
                "visible": String(store.visibleItems.count),
                "total": String(total),
            ])
        } else if checked > 0 {
            window.subtitle = loc.gui("MAC_WINDOW_SUBTITLE_FILES_CHECKED", values: [
                "total": String(total),
                "checked": String(checked),
            ])
        } else {
            window.subtitle = loc.gui("MAC_WINDOW_SUBTITLE_FILES", values: [
                "total": String(total),
            ])
        }

        let idle = store.canRunEngine
        openFolderItem?.isEnabled = idle
        loadFromGameItem?.isEnabled = idle
        addFilesItem?.isEnabled = idle
        retryFailedItem?.isEnabled = idle && !store.failedItems.isEmpty
        loadFromGameItem?.menu.update()

        if !store.isFilterActive, let field = searchToolbarItem?.searchField, !field.stringValue.isEmpty {
            field.stringValue = ""
        }

        updateLogBadge()
        toolbar?.validateVisibleItems()
    }

    private func updateLogBadge() {
        guard let toggleLogItem else { return }
        let collapsed = mainSplitViewController.workspaceSplitViewController.isLogCollapsed
        let failed = store.failedItems.count
        if failed > 0 && collapsed {
            toggleLogItem.badge = .count(failed)
        } else if store.unreadLogWarningOrError && collapsed {
            toggleLogItem.badge = .text("!")
        } else {
            toggleLogItem.badge = nil
        }
    }

    // MARK: - NSToolbarDelegate

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.loadFromGame,
            ToolbarID.openFolder,
            ToolbarID.addFiles,
            .flexibleSpace,
            ToolbarID.search,
            ToolbarID.toggleLog,
            ToolbarID.settings,
            ToolbarID.more,
            .inspectorTrackingSeparator,
            .toggleInspector,
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.loadFromGame,
            ToolbarID.openFolder,
            ToolbarID.addFiles,
            ToolbarID.search,
            ToolbarID.retryFailed,
            ToolbarID.toggleLog,
            ToolbarID.settings,
            ToolbarID.more,
            .inspectorTrackingSeparator,
            .toggleInspector,
            .space,
            .flexibleSpace,
        ]
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let loc = store.localization
        switch itemIdentifier {
        case ToolbarID.openFolder:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("OPEN_FOLDER")
            item.paletteLabel = loc.gui("OPEN_FOLDER")
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: loc.gui("OPEN_FOLDER"))
            item.target = self
            item.action = #selector(openFolder(_:))
            item.isBordered = true
            openFolderItem = item
            return item

        case ToolbarID.loadFromGame:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("LOAD_FROM_GAME")
            item.paletteLabel = loc.gui("LOAD_FROM_GAME")
            item.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: loc.gui("LOAD_FROM_GAME"))
            item.target = self
            item.action = #selector(loadFromGame(_:))
            item.showsIndicator = true
            item.isBordered = true
            loadFromGameItem = item
            rebuildLoadFromGameMenu()
            return item

        case ToolbarID.addFiles:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("ADD_FILES")
            item.paletteLabel = loc.gui("ADD_FILES")
            item.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: loc.gui("ADD_FILES"))
            item.target = self
            item.action = #selector(addFiles(_:))
            item.isBordered = true
            addFilesItem = item
            return item

        case ToolbarID.search:
            let item = NSSearchToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("MAC_TOOLBAR_FILTER_LABEL")
            item.paletteLabel = loc.gui("MAC_TOOLBAR_FILTER_LABEL")
            item.preferredWidthForSearchField = 220
            item.resignsFirstResponderWithCancel = true
            item.searchField.delegate = self
            item.searchField.placeholderString = loc.gui("MAC_TOOLBAR_FILTER_PLACEHOLDER")
            searchToolbarItem = item
            return item

        case ToolbarID.toggleLog:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("LOG")
            item.paletteLabel = loc.gui("LOG")
            item.image = NSImage(systemSymbolName: "rectangle.bottomthird.inset.filled", accessibilityDescription: loc.gui("LOG"))
            item.target = self
            item.action = #selector(toggleLogDrawer(_:))
            item.isBordered = true
            toggleLogItem = item
            updateLogBadge()
            return item

        case ToolbarID.settings:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("SETTINGS_TITLE")
            item.paletteLabel = loc.gui("SETTINGS_TITLE")
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: loc.gui("SETTINGS_TITLE"))
            item.target = self
            item.action = #selector(openSettings(_:))
            item.isBordered = true
            settingsItem = item
            return item

        case ToolbarID.more:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("MORE_TIP")
            item.paletteLabel = loc.gui("MORE_TIP")
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: loc.gui("MORE_TIP"))
            item.showsIndicator = false
            item.isBordered = true
            moreToolbarItem = item
            rebuildMoreMenu()
            return item

        case ToolbarID.retryFailed:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = loc.gui("RETRY_FAILED")
            item.paletteLabel = loc.gui("RETRY_FAILED")
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: loc.gui("RETRY_FAILED"))
            item.target = self
            item.action = #selector(retryFailed(_:))
            item.isBordered = true
            retryFailedItem = item
            return item

        case .inspectorTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(
                identifier: itemIdentifier,
                splitView: mainSplitViewController.splitView,
                dividerIndex: 0
            )

        default:
            return nil
        }
    }

    private func rebuildMoreMenu() {
        let loc = store.localization
        let menu = NSMenu()

        let openOut = NSMenuItem(title: loc.gui("OPEN_OUTPUT_FOLDER"), action: #selector(openOutputFolder(_:)), keyEquivalent: "")
        openOut.target = self
        menu.addItem(openOut)

        let recovered = NSMenuItem(title: loc.gui("SHOW_RECOVERED_KEYS"), action: #selector(showRecoveredKeys(_:)), keyEquivalent: "")
        recovered.target = self
        menu.addItem(recovered)

        menu.addItem(.separator())

        let updates = NSMenuItem(title: loc.gui("CHECK_FOR_UPDATES"), action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        updates.target = self
        menu.addItem(updates)

        let history = NSMenuItem(title: loc.gui("RELEASE_HISTORY_MENU"), action: #selector(openReleaseHistory(_:)), keyEquivalent: "")
        history.target = self
        menu.addItem(history)

        let about = NSMenuItem(title: loc.gui("ABOUT_CHARLOTTE"), action: #selector(openAboutPanel(_:)), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        moreToolbarItem?.menu = menu
    }

    private func rebuildLoadFromGameMenu() {
        guard let loadFromGameItem else { return }
        loadFromGameItem.menu = makeLoadFromGameMenu()
    }

    private func makeLoadFromGameMenu() -> NSMenu {
        let loc = store.localization
        let menu = NSMenu()
        let installs = store.discoveredGameInstalls

        if installs.isEmpty {
            let empty = NSMenuItem(title: loc.gui("GAME_NOT_FOUND_MESSAGE"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for install in installs {
                let regionBadge = install.region == .cn
                    ? loc.gui("MAC_GAME_REGION_CN")
                    : loc.gui("MAC_GAME_REGION_GLOBAL")
                let sourceBadge = install.isManual
                    ? loc.gui("MAC_GAME_SOURCE_MANUAL")
                    : loc.gui("MAC_GAME_SOURCE_AUTO")
                let title = "\(regionBadge) · \(sourceBadge) · \(install.gameDirectory.lastPathComponent)"
                let target = MenuClosureTarget(
                    validator: { [weak self] in self?.store.canRunEngine ?? false }
                ) { [weak self] in
                    self?.loadCutscenes(from: install)
                }
                let item = NSMenuItem(title: title, action: #selector(MenuClosureTarget.invoke), keyEquivalent: "")
                item.target = target
                item.representedObject = target
                item.subtitle = install.gameDirectory.path
                item.image = NSImage(
                    systemSymbolName: install.region == .cn ? "globe.asia.australia" : "globe",
                    accessibilityDescription: nil
                )
                item.preferredImageVisibility = .visible
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let refresh = NSMenuItem(
            title: loc.gui("MAC_GAME_REFRESH_INSTALLATIONS"),
            action: #selector(refreshGameDiscovery(_:)),
            keyEquivalent: ""
        )
        refresh.target = self
        menu.addItem(refresh)

        return menu
    }

    private func presentLoadFromGameAction(from anchorView: NSView) {
        guard store.canRunEngine else { return }
        if store.discoveredGameInstalls.isEmpty {
            store.refreshGameDiscovery()
        }
        let installs = store.discoveredGameInstalls
        if installs.count == 1 {
            loadCutscenes(from: installs[0])
        } else if installs.count > 1 {
            let menu = makeLoadFromGameMenu()
            let origin = NSPoint(x: 0, y: anchorView.bounds.height + 4)
            menu.popUp(positioning: nil, at: origin, in: anchorView)
        } else {
            store.appendLog(level: .warning, message: store.localization.gui("GAME_NOT_FOUND_MESSAGE"))
        }
    }

    // MARK: - NSSearchFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField else { return }
        store.setFilter(searchText: field.stringValue)
    }

    // MARK: - Escape Handling (`cancelOperation`)

    public override func cancelOperation(_ sender: Any?) {
        if let searchItem = searchToolbarItem,
           searchItem.searchField.currentEditor() != nil || !searchItem.searchField.stringValue.isEmpty {
            searchItem.searchField.stringValue = ""
            searchItem.endSearchInteraction()
            store.setFilter(searchText: "")
            return
        }
        if store.isBusy {
            store.cancelOrForceStop()
            return
        }
        if !store.selectedItemIDs.isEmpty {
            mainSplitViewController.workspaceSplitViewController.queueViewController.tableView.deselectAll(nil)
            store.setSelectedItemIDs([])
        }
    }

    // MARK: - Responder Chain Actions & Validation

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.action {
        case #selector(openFolder(_:)),
             #selector(loadFromGame(_:)),
             #selector(addFiles(_:)):
            return store.canRunEngine
        case #selector(retryFailed(_:)):
            return store.canRunEngine && !store.failedItems.isEmpty
        case #selector(toggleInspector(_:)),
             #selector(toggleInspectorPane(_:)),
             #selector(toggleLogDrawer(_:)),
             #selector(openSettings(_:)):
            return true
        default:
            return true
        }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openFolder(_:)),
             #selector(loadFromGame(_:)),
             #selector(addFiles(_:)),
             #selector(refreshGameDiscovery(_:)):
            return store.canRunEngine
        case #selector(startPrimaryRun(_:)):
            return store.canRunEngine && !store.primaryRunTargets.isEmpty
        case #selector(startAllItems(_:)):
            return store.canRunEngine && !store.allItems.isEmpty
        case #selector(skipCurrentFile(_:)):
            return store.isRunningJobs && !store.isStopping && store.currentJobFileName != nil
        case #selector(cancelActiveRun(_:)):
            return store.isBusy
        case #selector(recoverSelectedKeys(_:)):
            let targets = activeCommandTargets()
            return store.canRunEngine && targets.contains { !$0.streamCipher }
        case #selector(setKeyManuallyForSelected(_:)):
            return store.canRunEngine && activeCommandTargets().count == 1
        case #selector(copyVideoKeyForSelected(_:)):
            let targets = activeCommandTargets()
            return targets.count == 1 && targets[0].videoKey != nil
        case #selector(retryFailed(_:)):
            return store.canRunEngine && !store.failedItems.isEmpty
        case #selector(reencodeNotEncoded(_:)):
            return store.canRunEngine && !store.notEncodedItems.isEmpty
        case #selector(uncheckAllItems(_:)):
            return !store.isRunningJobs && !store.checkedItems.isEmpty
        case #selector(checkAllVisibleItems(_:)):
            return !store.isRunningJobs && !store.visibleItems.isEmpty
        case #selector(removeSelectedItems(_:)):
            return store.canRunEngine && !store.selectedItemIDs.isEmpty
        case #selector(toggleInspector(_:)),
             #selector(toggleInspectorPane(_:)):
            return true
        default:
            return true
        }
    }

    private func activeCommandTargets() -> [QueueItem] {
        let selected = store.selectedItems
        if !selected.isEmpty { return selected }
        return store.checkedItems
    }

    @objc public func openFolder(_ sender: Any?) {
        guard store.canRunEngine, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self, self.store.canRunEngine else { return }
                self.store.addURLs([url], replaceExisting: true)
            }
        }
    }

    @objc public func addFiles(_ sender: Any?) {
        guard store.canRunEngine, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = store.localization.gui("ADD_FILES_TITLE")
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, !panel.urls.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.store.canRunEngine else { return }
                self.store.addURLs(panel.urls, replaceExisting: false)
            }
        }
    }

    @objc public func loadFromGame(_ sender: Any?) {
        guard store.canRunEngine else { return }
        if store.discoveredGameInstalls.isEmpty {
            store.refreshGameDiscovery()
        }
        guard let first = store.discoveredGameInstalls.first else {
            store.appendLog(level: .warning, message: store.localization.gui("GAME_NOT_FOUND_MESSAGE"))
            return
        }
        loadCutscenes(from: first)
    }

    private func loadCutscenes(from install: DiscoveredGameInstall) {
        guard store.canRunEngine else { return }
        guard let videoDir = install.videoDirectory else {
            store.appendLog(
                level: .warning,
                message: store.localization.gui("MAC_GAME_NO_VIDEO_ASSETS_LOG", values: [
                    "path": install.gameDirectory.path,
                ])
            )
            return
        }
        store.addURLs([videoDir], replaceExisting: true)
    }

    @objc public func refreshGameDiscovery(_ sender: Any?) {
        store.refreshGameDiscovery()
    }

    @objc public func startPrimaryRun(_ sender: Any?) {
        mainSplitViewController.outputRunBarAccessoryController.commitPendingOutputPath()
        store.startConversion()
    }

    @objc public func startAllItems(_ sender: Any?) {
        mainSplitViewController.outputRunBarAccessoryController.commitPendingOutputPath()
        store.startConversion(items: store.allItems)
    }

    @objc public func skipCurrentFile(_ sender: Any?) {
        store.skipCurrentFile()
    }

    @objc public func cancelActiveRun(_ sender: Any?) {
        store.cancelOrForceStop()
    }

    @objc public func recoverSelectedKeys(_ sender: Any?) {
        store.recoverKeys(for: activeCommandTargets())
    }

    @objc public func setKeyManuallyForSelected(_ sender: Any?) {
        let targets = activeCommandTargets()
        guard targets.count == 1 else { return }
        presentManualKeySheet(for: targets[0])
    }

    @objc public func copyVideoKeyForSelected(_ sender: Any?) {
        let targets = activeCommandTargets()
        guard targets.count == 1, let key = targets[0].videoKey else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    @objc public func retryFailed(_ sender: Any?) {
        store.retryFailed()
    }

    @objc public func reencodeNotEncoded(_ sender: Any?) {
        store.reencodeOverwrite(items: store.notEncodedItems)
    }

    @objc public func uncheckAllItems(_ sender: Any?) {
        store.uncheckAll()
    }

    @objc public func checkAllVisibleItems(_ sender: Any?) {
        store.checkAllVisible()
    }

    @objc public func removeSelectedItems(_ sender: Any?) {
        store.removeItems(withIDs: store.selectedItemIDs)
    }

    @objc public func toggleLogDrawer(_ sender: Any?) {
        mainSplitViewController.workspaceSplitViewController.toggleLogDrawer(animated: true)
        updateLogBadge()
    }

    @objc public func toggleInspector(_ sender: Any?) {
        mainSplitViewController.toggleInspector(sender)
    }

    @objc public func toggleInspectorPane(_ sender: Any?) {
        mainSplitViewController.toggleInspector(sender)
    }

    @objc public func focusQueueSearch(_ sender: Any?) {
        searchToolbarItem?.beginSearchInteraction()
    }

    @objc public func openOutputFolder(_ sender: Any?) {
        let outURL = store.resolvedOutputDirectoryURL
        if FileManager.default.fileExists(atPath: outURL.path) {
            NSWorkspace.shared.open(outURL)
        } else {
            store.appendLog(
                level: .info,
                message: store.localization.gui("NO_OUTPUT_FOLDER_LOG", values: ["folder": outURL.path])
            )
        }
    }

    @objc public func showRecoveredKeys(_ sender: Any?) {
        let url = store.paths.recoveredKeysFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            store.appendLog(
                level: .info,
                message: store.localization.gui("NO_RECOVERED_KEYS_LOG", values: ["path": url.path])
            )
        }
    }

    @objc public func openSettings(_ sender: Any?) {
        onShowSettings?()
    }

    @objc public func openReleaseHistory(_ sender: Any?) {
        onShowReleaseHistory?()
    }

    @objc public func openAboutPanel(_ sender: Any?) {
        onShowAbout?()
    }

    @objc public func checkForUpdates(_ sender: Any?) {
        onCheckForUpdates?()
    }

    @objc public func filterScopeAll(_ sender: Any?) {
        store.setFilter(scope: .all)
    }

    @objc public func filterScopeMissingKeys(_ sender: Any?) {
        store.setFilter(scope: .missingKey)
    }

    @objc public func filterScopeNotEncoded(_ sender: Any?) {
        store.setFilter(scope: .notEncoded)
    }

    @objc public func filterScopeErrors(_ sender: Any?) {
        store.setFilter(scope: .errors)
    }

    // MARK: - Sheet Presentation Helpers

    private func revealOutput(for item: QueueItem) {
        if let outputPath = item.outputPath, FileManager.default.fileExists(atPath: outputPath) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: outputPath)])
            return
        }
        let predicted = item.predictedOutputURL(
            outputDirectory: store.resolvedOutputDirectoryURL,
            flatOutput: store.settings.options.flatOutput
        )
        if FileManager.default.fileExists(atPath: predicted.path) {
            NSWorkspace.shared.activateFileViewerSelecting([predicted])
        } else {
            openOutputFolder(nil)
        }
    }

    private func presentManualKeySheet(for item: QueueItem) {
        guard let window else { return }
        var holder: ManualKeySheetController?
        let sheet = ManualKeySheetController(item: item, localization: store.localization) { [weak self] key in
            if let holder {
                self?.activeSheetControllers.removeAll { $0 === holder }
            }
            if let key {
                self?.store.startConversion(items: [item], manualKey: key)
            }
        }
        holder = sheet
        activeSheetControllers.append(sheet)
        sheet.present(asSheetOn: window)
    }

    private func presentCardAssetDownloadSheet(
        matchingStems: [String],
        allowContinueWithoutCards: Bool,
        completion: @escaping (_ decision: MainStore.CardAssetPreflightDecision) -> Void
    ) {
        guard let window, let manager = store.assetManager, let manifest = store.cardsManifest else {
            completion(.proceedWithoutCards)
            return
        }
        var holder: AssetDownloadSheetController?
        let sheet = AssetDownloadSheetController(
            assetManager: manager,
            manifest: manifest,
            localization: store.localization,
            matchingStems: matchingStems,
            allowContinueWithoutCards: allowContinueWithoutCards
        ) { [weak self] decision in
            if let holder {
                self?.activeSheetControllers.removeAll { $0 === holder }
            }
            completion(decision)
        }
        holder = sheet
        activeSheetControllers.append(sheet)
        sheet.present(asSheetOn: window, autoStart: false)
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard store.isBusy else { return true }
        // Route close-while-busy through NSApp.terminate so AppDelegate presents a single
        // quit confirmation and executes bounded forceStopAndDrain() without double prompting.
        NSApp.terminate(sender)
        return false
    }
}
