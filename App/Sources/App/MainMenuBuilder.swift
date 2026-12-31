// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// Builds and live-relocalizes Charlotte's complete 7-menu macOS Menu Bar
/// (`Charlotte`, `File`, `Edit`, `Queue`, `View`, `Window`, `Help`).
///
/// AppKit renders menu bar titles from `submenu.title`, so live locale updates apply to both
/// `topLevelItem.title` and `topLevelItem.submenu?.title`.
@MainActor
public final class MainMenuBuilder {
    public let localization: LocalizationStore
    public let mainMenu: NSMenu

    // Top-level menu items & submenus retained for live 8-locale relocalization.
    private let appItem = NSMenuItem()
    private let fileItem = NSMenuItem()
    private let editItem = NSMenuItem()
    private let queueItem = NSMenuItem()
    private let viewItem = NSMenuItem()
    private let windowItem = NSMenuItem()
    private let helpItem = NSMenuItem()

    // Localized leaf items updated in-place on locale change.
    private let aboutItem = NSMenuItem(title: "", action: #selector(MainWindowController.openAboutPanel(_:)), keyEquivalent: "")
    private let checkUpdatesItem = NSMenuItem(title: "", action: #selector(MainWindowController.checkForUpdates(_:)), keyEquivalent: "")
    private let releaseHistoryItem = NSMenuItem(title: "", action: #selector(MainWindowController.openReleaseHistory(_:)), keyEquivalent: "")
    private let settingsItem = NSMenuItem(title: "", action: #selector(MainWindowController.openSettings(_:)), keyEquivalent: ",")
    private let hideItem = NSMenuItem(title: "", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    private let hideOthersItem = NSMenuItem(title: "", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    private let showAllItem = NSMenuItem(title: "", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

    private let openFolderItem = NSMenuItem(title: "", action: #selector(MainWindowController.openFolder(_:)), keyEquivalent: "o")
    private let loadFromGameItem = NSMenuItem(title: "", action: #selector(MainWindowController.loadFromGame(_:)), keyEquivalent: "l")
    private let addFilesItem = NSMenuItem(title: "", action: #selector(MainWindowController.addFiles(_:)), keyEquivalent: "O")
    private let openOutputItem = NSMenuItem(title: "", action: #selector(MainWindowController.openOutputFolder(_:)), keyEquivalent: "o")
    private let showRecoveredKeysItem = NSMenuItem(title: "", action: #selector(MainWindowController.showRecoveredKeys(_:)), keyEquivalent: "")
    private let closeWindowItem = NSMenuItem(title: "", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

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

    private let toggleInspectorItem = NSMenuItem(title: "", action: #selector(MainWindowController.toggleInspectorPane(_:)), keyEquivalent: "i")
    private let toggleLogItem = NSMenuItem(title: "", action: #selector(MainWindowController.toggleLogDrawer(_:)), keyEquivalent: "l")

    private let reportIssueItem = NSMenuItem(title: "", action: #selector(AppDelegate.openIssueTracker(_:)), keyEquivalent: "")
    private let licenseItem = NSMenuItem(title: "", action: #selector(AppDelegate.openLicensePage(_:)), keyEquivalent: "")
    private let githubItem = NSMenuItem(title: "", action: #selector(AppDelegate.openGitHubRepository(_:)), keyEquivalent: "")

    public init(localization: LocalizationStore) {
        self.localization = localization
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
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find…", action: #selector(MainWindowController.focusQueueSearch(_:)), keyEquivalent: "f")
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
        viewMenu.addItem(toggleInspectorItem)
        viewMenu.addItem(toggleLogItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Filter: All", action: #selector(MainWindowController.filterScopeAll(_:)), keyEquivalent: "")
        viewMenu.addItem(withTitle: "Filter: Missing Keys", action: #selector(MainWindowController.filterScopeMissingKeys(_:)), keyEquivalent: "")
        viewMenu.addItem(withTitle: "Filter: Not Encoded", action: #selector(MainWindowController.filterScopeNotEncoded(_:)), keyEquivalent: "")
        viewMenu.addItem(withTitle: "Filter: Errors", action: #selector(MainWindowController.filterScopeErrors(_:)), keyEquivalent: "")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Customize Toolbar…", action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: "")
        let fsItem = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fsItem.keyEquivalentModifierMask = [.control, .command]
        viewMenu.addItem(fsItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // 6. Window Menu
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        // 7. Help Menu
        let helpMenu = NSMenu(title: "Help")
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

        aboutItem.title = loc.gui("ABOUT_CHARLOTTE")
        checkUpdatesItem.title = loc.gui("CHECK_FOR_UPDATES")
        releaseHistoryItem.title = loc.gui("RELEASE_HISTORY_MENU")
        settingsItem.title = "\(loc.gui("SETTINGS_TITLE"))…"
        hideItem.title = "Hide Charlotte"
        hideOthersItem.title = "Hide Others"
        showAllItem.title = "Show All"
        quitItem.title = "\(loc.gui("EXIT")) Charlotte"

        openFolderItem.title = "\(loc.gui("OPEN_FOLDER"))…"
        loadFromGameItem.title = loc.gui("LOAD_FROM_GAME")
        addFilesItem.title = "\(loc.gui("ADD_FILES"))…"
        openOutputItem.title = loc.gui("OPEN_OUTPUT_FOLDER")
        showRecoveredKeysItem.title = loc.gui("SHOW_RECOVERED_KEYS")
        closeWindowItem.title = loc.gui("CLOSE")

        startRunItem.title = loc.gui("START")
        startAllItem.title = "\(loc.gui("START")) (All)"
        skipFileItem.title = loc.gui("SKIP_FILE")
        cancelRunItem.title = loc.gui("CANCEL")
        recoverKeyItem.title = loc.gui("RECOVER_KEY")
        setKeyItem.title = loc.gui("SET_KEY_MANUALLY")
        copyKeyItem.title = loc.gui("COPY_VIDEO_KEY")
        retryFailedItem.title = loc.gui("RETRY_FAILED")
        reencodeNotEncodedItem.title = "Re-encode \(loc.gui("STATUS_NOT_ENCODED")) (Overwrite)"
        checkAllItem.title = "Check All Visible"
        uncheckAllItem.title = loc.gui("UNCHECK_ALL")
        removeQueueItem.title = loc.gui("REMOVE_FROM_QUEUE")

        toggleInspectorItem.title = "Toggle Inspector"
        toggleLogItem.title = loc.gui("LOG")

        githubItem.title = loc.gui("VIEW_ON_GITHUB")
        reportIssueItem.title = loc.gui("REPORT_ISSUE")
        licenseItem.title = "\(loc.gui("LICENSE")) (GPL-3.0)"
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
