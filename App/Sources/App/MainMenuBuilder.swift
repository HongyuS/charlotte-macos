// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// Builds and live-relocalizes Charlotte's complete 7-menu macOS Menu Bar
/// (`Charlotte`, `File`, `Edit`, `Queue`, `View`, `Window`, `Help`).
///
/// AppKit renders menu bar titles from `submenu.title`, so live locale updates apply to both
/// `topLevelItem.title` and `topLevelItem.submenu?.title`. App-global items target `AppDelegate`
/// directly so they stay enabled regardless of which window is key.
@MainActor
public final class MainMenuBuilder {
    public let localization: LocalizationStore
    public let mainMenu: NSMenu
    private weak var appDelegate: AppDelegate?

    // Top-level menu items & submenus retained for live 8-locale relocalization.
    private let appItem = NSMenuItem()
    private let fileItem = NSMenuItem()
    private let editItem = NSMenuItem()
    private let queueItem = NSMenuItem()
    private let viewItem = NSMenuItem()
    private let windowItem = NSMenuItem()
    private let helpItem = NSMenuItem()

    // 1. Application menu items
    private let aboutItem = NSMenuItem(title: "", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: "")
    private let checkUpdatesItem = NSMenuItem(title: "", action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
    private let releaseHistoryItem = NSMenuItem(title: "", action: #selector(AppDelegate.showReleaseHistory(_:)), keyEquivalent: "")
    private let settingsItem = NSMenuItem(title: "", action: #selector(AppDelegate.openSettings(_:)), keyEquivalent: ",")
    private let hideItem = NSMenuItem(title: "", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    private let hideOthersItem = NSMenuItem(title: "", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    private let showAllItem = NSMenuItem(title: "", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

    // 2. File menu items
    private let openFolderItem = NSMenuItem(title: "", action: #selector(MainWindowController.openFolder(_:)), keyEquivalent: "o")
    private let loadFromGameItem = NSMenuItem(title: "", action: #selector(MainWindowController.loadFromGame(_:)), keyEquivalent: "l")
    private let addFilesItem = NSMenuItem(title: "", action: #selector(MainWindowController.addFiles(_:)), keyEquivalent: "O")
    private let openOutputItem = NSMenuItem(title: "", action: #selector(MainWindowController.openOutputFolder(_:)), keyEquivalent: "o")
    private let showRecoveredKeysItem = NSMenuItem(title: "", action: #selector(MainWindowController.showRecoveredKeys(_:)), keyEquivalent: "")
    private let closeWindowItem = NSMenuItem(title: "", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

    // 3. Edit menu items
    private let undoItem = NSMenuItem(title: "", action: Selector(("undo:")), keyEquivalent: "z")
    private let redoItem = NSMenuItem(title: "", action: Selector(("redo:")), keyEquivalent: "Z")
    private let cutItem = NSMenuItem(title: "", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    private let copyItem = NSMenuItem(title: "", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    private let pasteItem = NSMenuItem(title: "", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    private let deleteItem = NSMenuItem(title: "", action: #selector(NSText.delete(_:)), keyEquivalent: "")
    private let selectAllItem = NSMenuItem(title: "", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
    private let findItem = NSMenuItem(title: "", action: #selector(MainWindowController.focusQueueSearch(_:)), keyEquivalent: "f")

    // 4. Queue menu items
    private let startRunItem = NSMenuItem(title: "", action: #selector(MainWindowController.startPrimaryRun(_:)), keyEquivalent: "\r")
    private let startAllItem = NSMenuItem(title: "", action: #selector(MainWindowController.startAllItems(_:)), keyEquivalent: "\r")
    private let skipFileItem = NSMenuItem(title: "", action: #selector(MainWindowController.skipCurrentFile(_:)), keyEquivalent: "s")
    private let cancelRunItem = NSMenuItem(title: "", action: #selector(MainWindowController.cancelActiveRun(_:)), keyEquivalent: ".")
    private let recoverKeyItem = NSMenuItem(title: "", action: #selector(MainWindowController.recoverSelectedKeys(_:)), keyEquivalent: "r")
    private let setKeyItem = NSMenuItem(title: "", action: #selector(MainWindowController.setKeyManuallyForSelected(_:)), keyEquivalent: "k")
    private let copyKeyItem = NSMenuItem(title: "", action: #selector(MainWindowController.copyVideoKeyForSelected(_:)), keyEquivalent: "C")
    private let retryFailedItem = NSMenuItem(title: "", action: #selector(MainWindowController.retryFailed(_:)), keyEquivalent: "r")
    private let reencodeNotEncodedItem = NSMenuItem(title: "", action: #selector(MainWindowController.reencodeNotEncoded(_:)), keyEquivalent: "")
    private let checkAllItem = NSMenuItem(title: "", action: #selector(MainWindowController.checkAllVisibleItems(_:)), keyEquivalent: "")
    private let uncheckAllItem = NSMenuItem(title: "", action: #selector(MainWindowController.uncheckAllItems(_:)), keyEquivalent: "")
    private let removeQueueItem = NSMenuItem(title: "", action: #selector(MainWindowController.removeSelectedItems(_:)), keyEquivalent: "\u{8}")

    // 5. View menu items
    private let toggleInspectorItem = NSMenuItem(title: "", action: #selector(MainWindowController.toggleInspectorPane(_:)), keyEquivalent: "i")
    private let toggleLogItem = NSMenuItem(title: "", action: #selector(MainWindowController.toggleLogDrawer(_:)), keyEquivalent: "l")
    private let filterAllItem = NSMenuItem(title: "", action: #selector(MainWindowController.filterScopeAll(_:)), keyEquivalent: "")
    private let filterMissingKeysItem = NSMenuItem(title: "", action: #selector(MainWindowController.filterScopeMissingKeys(_:)), keyEquivalent: "")
    private let filterNotEncodedItem = NSMenuItem(title: "", action: #selector(MainWindowController.filterScopeNotEncoded(_:)), keyEquivalent: "")
    private let filterErrorsItem = NSMenuItem(title: "", action: #selector(MainWindowController.filterScopeErrors(_:)), keyEquivalent: "")
    private let customizeToolbarItem = NSMenuItem(title: "", action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: "")
    private let fullScreenItem = NSMenuItem(title: "", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")

    // 6. Window menu items
    private let minimizeItem = NSMenuItem(title: "", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    private let zoomItem = NSMenuItem(title: "", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    private let bringAllToFrontItem = NSMenuItem(title: "", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")

    // 7. Help menu items
    private let githubItem = NSMenuItem(title: "", action: #selector(AppDelegate.openGitHubRepository(_:)), keyEquivalent: "")
    private let reportIssueItem = NSMenuItem(title: "", action: #selector(AppDelegate.openIssueTracker(_:)), keyEquivalent: "")
    private let licenseItem = NSMenuItem(title: "", action: #selector(AppDelegate.openLicensePage(_:)), keyEquivalent: "")

    public init(localization: LocalizationStore, appDelegate: AppDelegate? = nil) {
        self.localization = localization
        self.appDelegate = appDelegate
        self.mainMenu = NSMenu(title: "MainMenu")
        buildMenus()
        reapplyLocalization()
    }

    public func install(on application: NSApplication = .shared) {
        application.mainMenu = mainMenu
        if let windowsMenu = windowItem.submenu {
            application.windowsMenu = windowsMenu
        }
        if let helpMenu = helpItem.submenu {
            application.helpMenu = helpMenu
        }
    }

    private func buildMenus() {
        // 1. Charlotte (Application Menu)
        let appMenu = NSMenu(title: "Charlotte")
        aboutItem.target = appDelegate
        checkUpdatesItem.target = appDelegate
        releaseHistoryItem.target = appDelegate
        settingsItem.target = appDelegate
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]

        appMenu.addItem(aboutItem)
        appMenu.addItem(checkUpdatesItem)
        appMenu.addItem(releaseHistoryItem)
        appMenu.addItem(.separator())
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(hideItem)
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(showAllItem)
        appMenu.addItem(.separator())
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // 2. File Menu
        let fileMenu = NSMenu(title: "File")
        addFilesItem.keyEquivalentModifierMask = [.command, .shift]
        openOutputItem.keyEquivalentModifierMask = [.command, .option]
        loadFromGameItem.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: nil)
        loadFromGameItem.preferredImageVisibility = .visible

        fileMenu.addItem(openFolderItem)
        fileMenu.addItem(loadFromGameItem)
        fileMenu.addItem(addFilesItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(openOutputItem)
        fileMenu.addItem(showRecoveredKeysItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(closeWindowItem)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // 3. Edit Menu
        let editMenu = NSMenu(title: "Edit")
        redoItem.keyEquivalentModifierMask = [.command, .shift]

        editMenu.addItem(undoItem)
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(cutItem)
        editMenu.addItem(copyItem)
        editMenu.addItem(pasteItem)
        editMenu.addItem(deleteItem)
        editMenu.addItem(selectAllItem)
        editMenu.addItem(.separator())
        editMenu.addItem(findItem)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // 4. Queue Menu (Live packet capture attaches only when CaptureFeatureProviding is registered)
        let queueMenu = NSMenu(title: "Queue")
        startRunItem.keyEquivalentModifierMask = [.command]
        startAllItem.keyEquivalentModifierMask = [.command, .shift]
        skipFileItem.keyEquivalentModifierMask = [.command, .option]
        cancelRunItem.keyEquivalentModifierMask = [.command]
        copyKeyItem.keyEquivalentModifierMask = [.command, .shift]
        retryFailedItem.keyEquivalentModifierMask = [.command, .option]

        reencodeNotEncodedItem.image = NSImage(
            systemSymbolName: "exclamationmark.triangle",
            accessibilityDescription: nil
        )
        reencodeNotEncodedItem.preferredImageVisibility = .visible

        queueMenu.addItem(startRunItem)
        queueMenu.addItem(startAllItem)
        queueMenu.addItem(skipFileItem)
        queueMenu.addItem(cancelRunItem)
        queueMenu.addItem(.separator())
        queueMenu.addItem(recoverKeyItem)
        queueMenu.addItem(setKeyItem)
        queueMenu.addItem(copyKeyItem)
        queueMenu.addItem(retryFailedItem)
        queueMenu.addItem(reencodeNotEncodedItem)
        queueMenu.addItem(.separator())
        queueMenu.addItem(checkAllItem)
        queueMenu.addItem(uncheckAllItem)
        queueMenu.addItem(removeQueueItem)
        queueItem.submenu = queueMenu
        mainMenu.addItem(queueItem)

        // 5. View Menu
        let viewMenu = NSMenu(title: "View")
        toggleInspectorItem.keyEquivalentModifierMask = [.command, .option]
        toggleLogItem.keyEquivalentModifierMask = [.command, .option]
        fullScreenItem.keyEquivalentModifierMask = [.control, .command]

        viewMenu.addItem(toggleInspectorItem)
        viewMenu.addItem(toggleLogItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(filterAllItem)
        viewMenu.addItem(filterMissingKeysItem)
        viewMenu.addItem(filterNotEncodedItem)
        viewMenu.addItem(filterErrorsItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(customizeToolbarItem)
        viewMenu.addItem(fullScreenItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // 6. Window Menu
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(minimizeItem)
        windowMenu.addItem(zoomItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(bringAllToFrontItem)
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        // 7. Help Menu
        let helpMenu = NSMenu(title: "Help")
        githubItem.target = appDelegate
        reportIssueItem.target = appDelegate
        licenseItem.target = appDelegate

        helpMenu.addItem(githubItem)
        helpMenu.addItem(reportIssueItem)
        helpMenu.addItem(.separator())
        helpMenu.addItem(licenseItem)
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
    }

    /// Re-applies all localized menu titles live across all 8 locales.
    ///
    /// AppKit renders top-level menu bar titles from `submenu.title`, not `item.title`,
    /// so every top-level menu updates both `item.title` and `item.submenu?.title`.
    public func reapplyLocalization() {
        let loc = localization
        let titles = Self.topLevelTitles(for: loc.currentLocale)

        setTopLevelTitle(appItem, "Charlotte")
        setTopLevelTitle(fileItem, titles.file)
        setTopLevelTitle(editItem, titles.edit)
        setTopLevelTitle(queueItem, titles.queue)
        setTopLevelTitle(viewItem, titles.view)
        setTopLevelTitle(windowItem, titles.window)
        setTopLevelTitle(helpItem, titles.help)

        // 1. Application Menu
        aboutItem.title = loc.gui("ABOUT_CHARLOTTE")
        checkUpdatesItem.title = loc.gui("CHECK_FOR_UPDATES")
        releaseHistoryItem.title = loc.gui("RELEASE_HISTORY_MENU")
        settingsItem.title = "\(loc.gui("SETTINGS_TITLE"))…"
        hideItem.title = loc.gui("MAC_MENU_HIDE_APP")
        hideOthersItem.title = loc.gui("MAC_MENU_HIDE_OTHERS")
        showAllItem.title = loc.gui("MAC_MENU_SHOW_ALL")
        quitItem.title = loc.gui("MAC_MENU_QUIT_APP")

        // 2. File Menu
        openFolderItem.title = "\(loc.gui("OPEN_FOLDER"))…"
        loadFromGameItem.title = loc.gui("LOAD_FROM_GAME")
        addFilesItem.title = "\(loc.gui("ADD_FILES"))…"
        openOutputItem.title = loc.gui("OPEN_OUTPUT_FOLDER")
        showRecoveredKeysItem.title = loc.gui("SHOW_RECOVERED_KEYS")
        closeWindowItem.title = loc.gui("CLOSE")

        // 3. Edit Menu
        undoItem.title = loc.gui("MAC_MENU_UNDO")
        redoItem.title = loc.gui("MAC_MENU_REDO")
        cutItem.title = loc.gui("MAC_MENU_CUT")
        copyItem.title = loc.gui("MAC_MENU_COPY")
        pasteItem.title = loc.gui("MAC_MENU_PASTE")
        deleteItem.title = loc.gui("MAC_MENU_DELETE")
        selectAllItem.title = loc.gui("MAC_MENU_SELECT_ALL")
        findItem.title = loc.gui("MAC_MENU_FIND")

        // 4. Queue Menu
        startRunItem.title = loc.gui("START")
        startAllItem.title = loc.gui("MAC_MENU_START_ALL")
        skipFileItem.title = loc.gui("SKIP_FILE")
        cancelRunItem.title = loc.gui("CANCEL")
        recoverKeyItem.title = loc.gui("RECOVER_KEY")
        setKeyItem.title = loc.gui("SET_KEY_MANUALLY")
        copyKeyItem.title = loc.gui("COPY_VIDEO_KEY")
        retryFailedItem.title = loc.gui("RETRY_FAILED")
        reencodeNotEncodedItem.title = loc.gui("MAC_MENU_REENCODE_NOT_ENCODED")
        checkAllItem.title = loc.gui("MAC_MENU_CHECK_ALL_VISIBLE")
        uncheckAllItem.title = loc.gui("UNCHECK_ALL")
        removeQueueItem.title = loc.gui("REMOVE_FROM_QUEUE")

        // 5. View Menu
        toggleInspectorItem.title = loc.gui("MAC_MENU_TOGGLE_INSPECTOR")
        toggleLogItem.title = loc.gui("LOG")
        filterAllItem.title = loc.gui("MAC_MENU_FILTER_ALL")
        filterMissingKeysItem.title = loc.gui("MAC_MENU_FILTER_MISSING_KEYS")
        filterNotEncodedItem.title = loc.gui("MAC_MENU_FILTER_NOT_ENCODED")
        filterErrorsItem.title = loc.gui("MAC_MENU_FILTER_ERRORS")
        customizeToolbarItem.title = loc.gui("MAC_MENU_CUSTOMIZE_TOOLBAR")
        fullScreenItem.title = loc.gui("MAC_MENU_ENTER_FULL_SCREEN")

        // 6. Window Menu
        minimizeItem.title = loc.gui("MAC_MENU_MINIMIZE")
        zoomItem.title = loc.gui("MAC_MENU_ZOOM")
        bringAllToFrontItem.title = loc.gui("MAC_MENU_BRING_ALL_TO_FRONT")

        // 7. Help Menu
        githubItem.title = loc.gui("VIEW_ON_GITHUB")
        reportIssueItem.title = loc.gui("REPORT_ISSUE")
        licenseItem.title = loc.gui("MAC_MENU_LICENSE_GPL3")
    }

    private func setTopLevelTitle(_ item: NSMenuItem, _ title: String) {
        item.title = title
        item.submenu?.title = title
    }

    /// Native top-level macOS menu bar titles for all 8 supported locales.
    public static func topLevelTitles(for locale: SupportedLocale) -> (
        file: String, edit: String, queue: String, view: String, window: String, help: String
    ) {
        switch locale {
        case .enUS: ("File", "Edit", "Queue", "View", "Window", "Help")
        case .esES: ("Archivo", "Edición", "Cola", "Visualización", "Ventana", "Ayuda")
        case .jaJP: ("ファイル", "編集", "キュー", "表示", "ウインドウ", "ヘルプ")
        case .koKR: ("파일", "편집", "대기열", "보기", "윈도우", "도움말")
        case .ptPT: ("Ficheiro", "Editar", "Fila", "Visualização", "Janela", "Ajuda")
        case .ruRU: ("Файл", "Правка", "Очередь", "Вид", "Окно", "Справка")
        case .zhCN: ("文件", "编辑", "队列", "显示", "窗口", "帮助")
        case .zhTW: ("檔案", "編輯", "佇列", "顯示方式", "視窗", "輔助說明")
        }
    }
}
