// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Darwin
import Foundation

/// Pure AppKit application delegate managing single-instance enforcement, Dock/Finder file opens,
/// quit-while-running confirmation & deterministic engine teardown, menu bar localization,
/// Settings, Release History, update checking, and the Standard macOS About panel.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public private(set) var store: MainStore!
    public private(set) var mainMenuBuilder: MainMenuBuilder!
    public private(set) var mainWindowController: MainWindowController!
    public private(set) var settingsWindowController: SettingsWindowController?
    public private(set) var releaseHistoryWindowController: ReleaseHistoryWindowController?

    private var pendingOpenURLs: [URL] = []
    private var localeObserverID: UUID?
    private var updateCheckTask: Task<Void, Never>?
    private var startupUpdateTask: Task<Void, Never>?
    private var isTerminating = false
    private var didReplyTerminate = false

    public func applicationWillFinishLaunching(_ notification: Notification) {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        if !Self.isRunningUnderUnitTests {
            enforceSingleInstance()
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // When hosted by Xcode's test runner (`CharlotteAppTests`), avoid presenting UI windows automatically.
        if Self.isRunningUnderUnitTests {
            return
        }

        NSApp.setActivationPolicy(.regular)

        let appStore = MainStore()
        self.store = appStore
        appStore.appearance.apply()

        let menuBuilder = MainMenuBuilder(localization: appStore.localization, appDelegate: self)
        menuBuilder.install()
        self.mainMenuBuilder = menuBuilder

        let mainWC = MainWindowController(store: appStore)
        mainWC.onShowSettings = { [weak self] in self?.showSettingsWindow() }
        mainWC.onShowSettingsTab = { [weak self] tab in self?.showSettingsWindow(selectingTab: tab) }
        mainWC.onShowReleaseHistory = { [weak self] in self?.showReleaseHistoryWindow() }
        mainWC.onShowAbout = { [weak self] in self?.showAboutPanel() }
        mainWC.onCheckForUpdates = { [weak self] in self?.checkForUpdatesNow() }
        self.mainWindowController = mainWC

        appStore.onBeforeStartRun = { [weak self] in
            self?.settingsWindowController?.flushPendingEdits()
            self?.mainWindowController?.mainSplitViewController.outputRunBarAccessoryController.commitPendingOutputPath()
        }

        localeObserverID = appStore.observeLocale { [weak self] _ in
            self?.mainMenuBuilder?.reapplyLocalization()
        }

        mainWC.showWindow(nil)
        mainWC.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Discover local Wine Genshin Impact installations and deliver any launch-dropped URLs.
        appStore.refreshGameDiscovery()
        if !pendingOpenURLs.isEmpty {
            let queued = pendingOpenURLs
            pendingOpenURLs.removeAll()
            appStore.addURLs(queued)
        }

        // Honor "Check for updates on startup" silently (only alert if a newer macOS release exists).
        if appStore.settings.checkForUpdatesOnStartup {
            scheduleStartupUpdateCheck()
        }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let store {
            store.addURLs(urls)
            mainWindowController?.window?.makeKeyAndOrderFront(nil)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Self.isRunningUnderUnitTests
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store, store.isBusy else {
            cleanupBeforeTerminate()
            return .terminateNow
        }
        if isTerminating {
            return .terminateLater
        }

        let confirmed = AlertPresenters.confirmQuitWhileRunning(
            on: mainWindowController?.window,
            localization: store.localization
        )
        guard confirmed else {
            return .terminateCancel
        }

        isTerminating = true
        didReplyTerminate = false
        settingsWindowController?.flushPendingEdits()

        let replyOnce: @MainActor () -> Void = { [weak self] in
            guard let self, !self.didReplyTerminate else { return }
            self.didReplyTerminate = true
            self.cleanupBeforeTerminate()
            sender.reply(toApplicationShouldTerminate: true)
        }

        Task { @MainActor in
            await store.forceStopAndDrain(timeout: .milliseconds(1_500))
            replyOnce()
        }

        return .terminateLater
    }

    private func cleanupBeforeTerminate() {
        updateCheckTask?.cancel()
        updateCheckTask = nil
        startupUpdateTask?.cancel()
        startupUpdateTask = nil
        if let localeObserverID, let store {
            store.removeObserver(localeObserverID)
            self.localeObserverID = nil
        }
        releaseHistoryWindowController?.cleanupObservers()
        settingsWindowController?.cleanupObservers()
        mainWindowController?.cleanupObservers()
    }

    // MARK: - App-Global Menu Actions

    @objc public func showAbout(_ sender: Any?) {
        showAboutPanel()
    }

    @objc public func checkForUpdates(_ sender: Any?) {
        checkForUpdatesNow()
    }

    @objc public func showReleaseHistory(_ sender: Any?) {
        showReleaseHistoryWindow()
    }

    @objc public func openSettings(_ sender: Any?) {
        showSettingsWindow()
    }

    // MARK: - Auxiliary Windows & Panels

    public func showSettingsWindow(selectingTab tab: SettingsTab? = nil) {
        guard let store else { return }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(store: store)
        }
        settingsWindowController?.present(selectingTab: tab)
    }

    public func showReleaseHistoryWindow() {
        guard let store else { return }
        if releaseHistoryWindowController == nil {
            releaseHistoryWindowController = ReleaseHistoryWindowController(store: store)
        }
        releaseHistoryWindowController?.presentAndRefresh()
    }

    public func showAboutPanel() {
        guard let store else { return }
        let loc = store.localization
        let shortVersion = UpdateChecker.currentAppVersion()
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"

        let credits = NSMutableAttributedString()
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]

        credits.append(NSAttributedString(string: "\(loc.gui("ABOUT_BLURB"))\n\n", attributes: baseAttrs))
        credits.append(NSAttributedString(
            string: "\(loc.gui("MAC_ABOUT_PORT_SUMMARY", values: ["version": shortVersion]))\n",
            attributes: baseAttrs
        ))
        credits.append(NSAttributedString(
            string: "\(loc.gui("MAC_ABOUT_LICENSE"))\n\n",
            attributes: baseAttrs
        ))

        credits.append(NSAttributedString(
            string: "\(loc.gui("MAC_ABOUT_REPO_MACOS"))\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .link: UpdateChecker.repositoryURL,
            ]
        ))

        if let upstreamURL = URL(string: "https://github.com/The-Steambird/charlotte") {
            credits.append(NSAttributedString(
                string: "\(loc.gui("MAC_ABOUT_REPO_UPSTREAM"))\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .link: upstreamURL,
                ]
            ))
        }

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Charlotte",
            .applicationVersion: shortVersion,
            .version: buildNumber,
            .credits: credits,
        ])
    }

    public func checkForUpdatesNow() {
        guard let store else { return }
        updateCheckTask?.cancel()
        store.appendLog(level: .info, message: store.localization.gui("MAC_UPDATE_CHECKING"))

        updateCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await UpdateChecker.checkForUpdates()
            guard !Task.isCancelled else { return }
            self.updateCheckTask = nil
            self.handleUpdateCheckResult(result, interactive: true)
        }
    }

    private func scheduleStartupUpdateCheck() {
        startupUpdateTask?.cancel()
        startupUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await UpdateChecker.checkForUpdates()
            guard !Task.isCancelled else { return }
            self.startupUpdateTask = nil
            self.handleUpdateCheckResult(result, interactive: false)
        }
    }

    private func handleUpdateCheckResult(_ result: UpdateCheckResult, interactive: Bool) {
        guard let store else { return }
        let loc = store.localization

        switch result {
        case .updateAvailable(let latest, let currentVersion):
            store.appendLog(
                level: .info,
                message: loc.gui("UPDATE_AVAILABLE_LOG", values: [
                    "latest": latest.tagName,
                    "current": currentVersion,
                ])
            )
            presentUpdateAvailableAlert(latest: latest, currentVersion: currentVersion)

        case .upToDate(let currentVersion):
            guard interactive else { return }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = loc.gui("MAC_UPDATE_UP_TO_DATE_TITLE")
            alert.informativeText = loc.gui("MAC_UPDATE_UP_TO_DATE_BODY", values: [
                "version": currentVersion,
            ])
            alert.addButton(withTitle: loc.gui("OK"))
            presentAlert(alert)

        case .noPublishedReleases:
            guard interactive else { return }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = loc.gui("MAC_UPDATE_UP_TO_DATE_TITLE")
            alert.informativeText = loc.gui("MAC_UPDATE_NO_RELEASES_BODY")
            alert.addButton(withTitle: loc.gui("OK"))
            presentAlert(alert)

        case .failed(let message):
            store.appendLog(
                level: .warning,
                message: loc.gui("UPDATE_CHECK_FAILED_LOG", values: ["reason": message])
            )
            guard interactive else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = loc.gui("MAC_UPDATE_CHECK_FAILED_TITLE")
            alert.informativeText = message
            alert.addButton(withTitle: loc.gui("OK"))
            presentAlert(alert)
        }
    }

    private func presentUpdateAvailableAlert(latest: GitHubRelease, currentVersion: String) {
        guard let store else { return }
        let loc = store.localization
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.gui("MAC_UPDATE_AVAILABLE_TITLE", values: [
            "version": latest.tagName,
        ])
        alert.informativeText = loc.gui("MAC_UPDATE_AVAILABLE_CURRENT", values: [
            "current": currentVersion,
        ])
        alert.addButton(withTitle: loc.gui("MAC_UPDATE_VIEW_ON_GITHUB"))
        alert.addButton(withTitle: loc.gui("MAC_UPDATE_OPEN_HISTORY"))
        alert.addButton(withTitle: loc.gui("LATER"))

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                let destination = ReleaseNotesFormatter.sanitizedExternalURL(from: latest.htmlURL)
                    ?? UpdateChecker.releasesPageURL
                NSWorkspace.shared.open(destination)
            case .alertSecondButtonReturn:
                self?.showReleaseHistoryWindow()
            default:
                break
            }
        }

        presentAlert(alert, completion: handleResponse)
    }

    private func presentAlert(
        _ alert: NSAlert,
        completion: (@MainActor (NSApplication.ModalResponse) -> Void)? = nil
    ) {
        let hostWindow = [NSApp.keyWindow, mainWindowController?.window]
            .compactMap { $0 }
            .first { $0.isVisible && $0.attachedSheet == nil }
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow) { response in
                Task { @MainActor in
                    completion?(response)
                }
            }
        } else {
            let response = alert.runModal()
            completion?(response)
        }
    }

    // MARK: - Help Menu Links

    @objc public func openGitHubRepository(_ sender: Any?) {
        NSWorkspace.shared.open(UpdateChecker.repositoryURL)
    }

    @objc public func openIssueTracker(_ sender: Any?) {
        if let url = URL(string: "https://github.com/HongyuS/charlotte-macos/issues") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc public func openLicensePage(_ sender: Any?) {
        if let url = URL(string: "https://www.gnu.org/licenses/gpl-3.0.html") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Single-Instance Enforcement

    private func enforceSingleInstance() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if let existing = running.first(where: { $0.processIdentifier != currentPID }) {
            existing.activate()
            NSApp.terminate(nil)
        }
    }

    private static var isRunningUnderUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
    }
}
