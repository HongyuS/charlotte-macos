// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Darwin
import Foundation

/// Pure AppKit application delegate managing single-instance enforcement, Dock/Finder file opens,
/// quit-while-running confirmation & deterministic engine teardown, menu bar localization,
/// Settings, Release History, and the Standard macOS About panel.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public private(set) var store: MainStore!
    public private(set) var mainMenuBuilder: MainMenuBuilder!
    public private(set) var mainWindowController: MainWindowController!
    public private(set) var settingsWindowController: SettingsWindowController?
    public private(set) var releaseHistoryWindowController: ReleaseHistoryWindowController?

    private var pendingOpenURLs: [URL] = []
    private var localeObserverID: UUID?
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

        let menuBuilder = MainMenuBuilder(localization: appStore.localization)
        menuBuilder.install()
        self.mainMenuBuilder = menuBuilder

        let mainWC = MainWindowController(store: appStore)
        mainWC.onShowSettings = { [weak self] in self?.showSettingsWindow() }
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
            self.settingsWindowController?.cleanupObservers()
            self.mainWindowController?.cleanupObservers()
            sender.reply(toApplicationShouldTerminate: true)
        }

        Task { @MainActor in
            await store.forceStopAndDrain(timeout: .milliseconds(1_500))
            replyOnce()
        }

        return .terminateLater
    }

    // MARK: - Auxiliary Windows & Panels

    public func showSettingsWindow() {
        guard let store else { return }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(store: store)
        }
        settingsWindowController?.present()
    }

    public func showReleaseHistoryWindow() {
        guard let store else { return }
        if releaseHistoryWindowController == nil {
            releaseHistoryWindowController = ReleaseHistoryWindowController(localization: store.localization)
        }
        releaseHistoryWindowController?.presentAndRefresh()
    }

    public func showAboutPanel() {
        guard let store else { return }
        let loc = store.localization
        let credits = NSMutableAttributedString()
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        credits.append(NSAttributedString(string: "\(loc.gui("ABOUT_BLURB"))\n\n", attributes: baseAttrs))
        credits.append(NSAttributedString(
            string: "Native macOS 27 Apple Silicon port of The-Steambird/charlotte (v\(CharlotteVersion.current)) & MonsieurVerite.\n",
            attributes: baseAttrs
        ))
        credits.append(NSAttributedString(
            string: "Licensed under GNU General Public License v3.0 (GPL-3.0-only).\n\n",
            attributes: baseAttrs
        ))

        if let repoURL = URL(string: "https://github.com/The-Steambird/charlotte") {
            credits.append(NSAttributedString(
                string: "Upstream: The-Steambird/charlotte\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .link: repoURL,
                ]
            ))
        }

        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? CharlotteVersion.current
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Charlotte",
            .applicationVersion: shortVersion,
            .version: buildNumber,
            .credits: credits,
        ])
    }

    public func checkForUpdatesNow() {
        showReleaseHistoryWindow()
    }

    // MARK: - Help Menu Links

    @objc public func openGitHubRepository(_ sender: Any?) {
        if let url = URL(string: "https://github.com/HongyuS/charlotte-macos") {
            NSWorkspace.shared.open(url)
        }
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
