// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation
import Testing
@testable import Charlotte

@Suite("Charlotte AppKit UI & Store Invariants")
@MainActor
struct CharlotteAppTests {
    private func makeIsolatedStore(
        initialLocale: SupportedLocale = .enUS
    ) throws -> (MainStore, URL) {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-app-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let paths = CharlottePaths(
            dataDirectory: tempRoot.appendingPathComponent("data", isDirectory: true),
            cacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true)
        )
        let defaultsSuite = UserDefaults(suiteName: "charlotte.test.\(UUID().uuidString)")!
        let store = MainStore(
            paths: paths,
            localization: LocalizationStore(initialLocale: initialLocale),
            enableGPU: false,
            autoSyncSubtitles: false,
            appearanceDefaults: defaultsSuite
        )
        return (store, tempRoot)
    }

    private func makeDummyUSMs(in dir: URL, names: [String]) throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for name in names {
            let url = dir.appendingPathComponent(name)
            try Data("CRID".utf8).write(to: url)
            urls.append(url)
        }
        return urls
    }

    @Test("Inspector selection is strictly decoupled from Column 0 batch checkmarks")
    func decoupledSelectionAndCheckmarks() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: [
            "Cs_01_Alpha.usm",
            "Cs_02_Beta.usm",
            "Cs_03_Gamma.usm",
            "Cs_04_Delta.usm",
        ])
        let added = store.addURLs(urls, autoProbe: false)
        #expect(added.count == 4)

        // Initially nothing checked -> primary run targets all 4.
        #expect(store.runButtonScope == .all(count: 4))
        #expect(store.primaryRunTargets.count == 4)
        #expect(store.visibleCheckedHeaderState == .off)

        // Check row 0 and Shift+Check row 2 -> 3 items checked (0, 1, 2).
        store.setChecked(true, forItemID: added[0].id, extendRange: false)
        store.setChecked(true, forItemID: added[2].id, extendRange: true)
        #expect(store.checkedItems.count == 3)
        #expect(store.runButtonScope == .checked(count: 3))
        #expect(store.visibleCheckedHeaderState == .mixed)

        // Clicking row 3 to inspect it MUST NOT wipe out the 3 batch checkmarks or narrow Start!
        store.setSelectedItemIDs([added[3].id])
        #expect(store.selectedItemIDs == [added[3].id])
        #expect(store.checkedItems.count == 3)
        #expect(store.runButtonScope == .checked(count: 3))
        #expect(Set(store.primaryRunTargets.map(\.id)) == Set([added[0].id, added[1].id, added[2].id]))

        // Space toggles checked state on focused row 3 -> all 4 now checked -> header state == .on.
        store.toggleChecked(forItemIDs: store.selectedItemIDs)
        #expect(store.checkedItems.count == 4)
        #expect(store.visibleCheckedHeaderState == .on)

        // Header tri-state click unchecks all visible rows without altering selection.
        store.toggleAllVisibleChecked()
        #expect(store.checkedItems.isEmpty)
        #expect(store.selectedItemIDs == [added[3].id])
        #expect(store.visibleCheckedHeaderState == .off)
    }

    @Test("v3.0.2 NotEncoded engine result preserves valid outputPath and excludes item from failedItems")
    func notEncodedFallbackEventLifecycle() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: [
            "Cs_Fallback.usm",
            "Cs_Fatal.usm",
        ])
        let added = store.addURLs(urls, autoProbe: false)
        #expect(added.count == 2)

        store.beginJobRun(activity: .converting, targets: added)
        store.handleEngineEvent(.jobStart(file: "Cs_Fallback.usm", stem: "Cs_Fallback"))
        store.handleEngineEvent(.stageStart(stage: EngineStage.ffmpeg.rawValue, total: 100, unit: "frames"))
        store.handleEngineEvent(.progress(stage: EngineStage.ffmpeg.rawValue, current: 50, total: 100))

        let midItem = try #require(store.allItems.first { $0.fileName == "Cs_Fallback.usm" })
        #expect(midItem.status == .running)
        #expect(midItem.progress == 0.5)

        // Emit v3.0.2 encode_failed fallback result.
        let fallbackPath = root.appendingPathComponent("out/Cs_Fallback.mkv").path
        store.handleEngineEvent(.result(
            file: "Cs_Fallback.usm",
            stem: "Cs_Fallback",
            outputPath: fallbackPath,
            status: .encodeFailed
        ))

        let fallbackItem = try #require(store.allItems.first { $0.fileName == "Cs_Fallback.usm" })
        #expect(fallbackItem.status == .notEncoded)
        #expect(fallbackItem.outputPath == fallbackPath)
        #expect(fallbackItem.progress == 1.0)
        #expect(fallbackItem.hasProgress == true)
        #expect(fallbackItem.detail == store.localization.gui("NOT_ENCODED_DETAIL"))
        #expect(store.notEncodedItems.map(\.fileName) == ["Cs_Fallback.usm"])
        #expect(store.failedItems.isEmpty)
        #expect(store.activeRunHadFailure == false)

        // Emit actual fatal error on second item and verify failedItems separation.
        store.handleEngineEvent(.jobStart(file: "Cs_Fatal.usm", stem: "Cs_Fatal"))
        store.handleEngineEvent(.error(file: "Cs_Fatal.usm", message: "Corrupted USM header"))

        #expect(store.failedItems.map(\.fileName) == ["Cs_Fatal.usm"])
        #expect(store.notEncodedItems.map(\.fileName) == ["Cs_Fallback.usm"])
        #expect(store.activeRunHadFailure == true)
    }

    @Test("Probe and key-recovery engine events populate queue metadata cleanly")
    func probeAndCrackEngineEvents() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: ["Cs_ZD_AQ703703_BCM_Girl.usm"])
        let added = store.addURLs(urls, autoProbe: false)
        store.beginJobRun(activity: .cracking, targets: added)

        store.handleEngineEvent(.probe(ProbeResult(
            file: "Cs_ZD_AQ703703_BCM_Girl.usm",
            stem: "Cs_ZD_AQ703703_BCM_Girl",
            hasKey: false,
            version: "7.3",
            subtitles: ["EN", "JP", "CHS"],
            streamCipher: false
        )))

        var item = try #require(store.allItems.first)
        #expect(item.isProbed == true)
        #expect(item.version == "7.3")
        #expect(item.keyState == .missing)
        #expect(item.subtitles == ["EN", "JP", "CHS"])
        #expect(item.hasNameCard == true)

        store.handleEngineEvent(.crack(CrackFileResult(
            file: "Cs_ZD_AQ703703_BCM_Girl.usm",
            stem: "Cs_ZD_AQ703703_BCM_Girl",
            combinedKey: 999,
            videoKey: 123456789,
            reason: nil
        )))
        item = try #require(store.allItems.first)
        #expect(item.keyState == .recovered)
        #expect(item.videoKey == "123456789")
        #expect(item.status == .done)
    }

    @Test("8-stem card asset pre-flight only triggers for cutscenes with animated name cards")
    func eightStemCardPreflightCheck() throws {
        let manifest = try CardsManifest.loadBundled()
        #expect(manifest.supportedStems.count == 8)

        // Non-card cutscenes must NOT require card downloads.
        #expect(!manifest.requiresCardAssets(forStems: ["Cs_MDAQ001_OP", "Cs_Liyue_Intro_Boy"]))

        // Gender-suffixed supported stem MUST match.
        #expect(manifest.requiresCardAssets(forStems: ["Cs_ZD_AQ703703_BCM_Girl"]))
        #expect(manifest.matchingCardStems(forStems: ["Cs_ZD_AQ703703_BCM_Girl"]) == ["Cs_ZD_AQ703703_BCM"])
    }

    @Test("Strict ASCII manual key validation rejects fullwidth digits and invalid hex")
    func manualKeyValidationStrictASCII() {
        #expect(ManualKeyValidator.validateLegacyVideoKey("6542161829131848") == "6542161829131848")
        #expect(ManualKeyValidator.validateLegacyVideoKey("  42  ") == "42")
        // Fullwidth Unicode digits must be rejected.
        #expect(ManualKeyValidator.validateLegacyVideoKey("１２３４５") == nil)
        #expect(ManualKeyValidator.validateLegacyVideoKey("-10") == nil)
        #expect(ManualKeyValidator.validateLegacyVideoKey("") == nil)

        // Valid 7.1+ stream key (56-bit audioKey + 32 ASCII hex chars)
        let validHex = "F9E9E1C5CF3A68DEFFA0A4D3DF665836"
        #expect(
            ManualKeyValidator.validateStreamKey(audioKey: "123456789", aesKey: validHex)
                == "123456789:f9e9e1c5cf3a68deffa0a4d3df665836"
        )
        // Audio key >= 2^56 must be rejected.
        let overflowAudio = String(UInt64(1) << 56)
        #expect(ManualKeyValidator.validateStreamKey(audioKey: overflowAudio, aesKey: validHex) == nil)
        // Fullwidth hex characters must be rejected.
        #expect(ManualKeyValidator.validateStreamKey(audioKey: "123", aesKey: "ｆ9e9e1c5cf3a68deffa0a4d3df665836") == nil)
        // Wrong length hex must be rejected.
        #expect(ManualKeyValidator.validateStreamKey(audioKey: "123", aesKey: "deadbeef") == nil)
    }

    @Test("MainMenuBuilder updates BOTH item.title, submenu.title, and leaf items across all 8 locales")
    func menuBarLiveRelocalizationAllEightLocales() throws {
        let loc = LocalizationStore(initialLocale: .enUS)
        let delegate = AppDelegate()
        let builder = MainMenuBuilder(localization: loc, appDelegate: delegate)

        for locale in SupportedLocale.allCases {
            loc.setLocale(locale)
            builder.reapplyLocalization()
            let expected = MainMenuBuilder.topLevelTitles(for: locale)
            let items = builder.mainMenu.items
            #expect(items.count == 7)
            #expect(items[1].title == expected.file)
            #expect(items[1].submenu?.title == expected.file)
            #expect(items[2].title == expected.edit)
            #expect(items[2].submenu?.title == expected.edit)
            #expect(items[3].title == expected.queue)
            #expect(items[3].submenu?.title == expected.queue)
            #expect(items[4].title == expected.view)
            #expect(items[4].submenu?.title == expected.view)
            #expect(items[5].title == expected.window)
            #expect(items[5].submenu?.title == expected.window)
            #expect(items[6].title == expected.help)
            #expect(items[6].submenu?.title == expected.help)

            // Verify previously hardcoded leaf items live-relocalize too.
            let appSubmenu = try #require(items[0].submenu)
            #expect(appSubmenu.items.first?.title == loc.gui("ABOUT_CHARLOTTE"))
            #expect(appSubmenu.items.first?.target === delegate)
            #expect(appSubmenu.items.last?.title == loc.gui("MAC_MENU_QUIT_APP"))

            let editSubmenu = try #require(items[2].submenu)
            #expect(editSubmenu.items.first?.title == loc.gui("MAC_MENU_UNDO"))

            let viewSubmenu = try #require(items[4].submenu)
            #expect(viewSubmenu.items.first?.title == loc.gui("MAC_MENU_TOGGLE_INSPECTOR"))

            let windowSubmenu = try #require(items[5].submenu)
            #expect(windowSubmenu.items.first?.title == loc.gui("MAC_MENU_MINIMIZE"))

            let helpSubmenu = try #require(items[6].submenu)
            #expect(helpSubmenu.items.last?.title == loc.gui("MAC_MENU_LICENSE_GPL3"))
            #expect(helpSubmenu.items.last?.target === delegate)
        }
    }

    @Test("Unified OutputDirectory resolves relative paths against ~/Movies/Charlotte")
    func unifiedOutputDirectoryResolution() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let defaultDir = CharlotteSettings.defaultOutputDirectory()
        #expect(store.resolvedOutputDirectoryURL.path == defaultDir)

        store.setOutputDirectory("Subfolder/Cutscenes")
        #expect(store.resolvedOutputDirectoryURL.path == "\(defaultDir)/Subfolder/Cutscenes")

        store.setOutputDirectory("/tmp/CharlotteCustomOut")
        #expect(store.resolvedOutputDirectoryURL.path == "/tmp/CharlotteCustomOut")
    }

    @Test("LogBuffer enforces 2,000-line ring cap and O(1) incremental reads")
    func logBufferRingAndIncrementalFetch() {
        var buffer = LogBuffer(capacity: 2_000)
        for i in 1...2_050 {
            buffer.append(level: .info, message: "Line \(i)")
        }
        #expect(buffer.count == 2_000)
        #expect(buffer.entries.first?.sequenceID == 51)
        #expect(buffer.entries.last?.sequenceID == 2_050)

        let delta = buffer.entries(after: 2_045)
        #expect(delta.count == 5)
        #expect(delta.first?.sequenceID == 2_046)
        #expect(delta.last?.sequenceID == 2_050)
    }

    @Test("ReleaseNotesFormatter strictly allows only http/https links and filters drafts")
    func releaseNotesSanitizationAndSorting() {
        #expect(ReleaseNotesFormatter.sanitizedExternalURL(from: "https://github.com/The-Steambird/charlotte") != nil)
        #expect(ReleaseNotesFormatter.sanitizedExternalURL(from: "http://example.com/test") != nil)
        #expect(ReleaseNotesFormatter.sanitizedExternalURL(from: "file:///etc/passwd") == nil)
        #expect(ReleaseNotesFormatter.sanitizedExternalURL(from: "javascript:alert(1)") == nil)
        #expect(ReleaseNotesFormatter.sanitizedExternalURL(from: "ftp://example.com/file") == nil)

        let releases = [
            GitHubRelease(tagName: "3.0.0", name: "3.0.0", body: nil, htmlURL: "https://example.com/0", draft: false, publishedAt: nil),
            GitHubRelease(tagName: "3.0.2", name: "3.0.2", body: nil, htmlURL: "https://example.com/2", draft: false, publishedAt: nil),
            GitHubRelease(tagName: "3.1.0", name: "Draft", body: nil, htmlURL: "https://example.com/d", draft: true, publishedAt: nil),
            GitHubRelease(tagName: "deps-2026.12.31", name: "Deps", body: nil, htmlURL: "https://example.com/x", draft: false, publishedAt: nil),
        ]
        let sorted = ReleaseNotesFormatter.filterAndSort(releases)
        #expect(sorted.map(\.tagName) == ["3.0.2", "3.0.0"])
    }

    @Test("x265Params preserves 3-state semantics (nil default vs explicit empty vs custom)")
    func x265ThreeStateSemantics() {
        var opts = RunOptions()
        #expect(opts.x265Params == nil)
        #expect(!opts.reencodes)

        // Writing default text back keeps x265Params == nil (preset auto-follow).
        let defaultLines = opts.x265ParamLines
        opts.x265ParamLines = defaultLines
        #expect(opts.x265Params == nil)

        // Explicit empty string clears tuning to bare preset (NOT nil).
        opts.x265ParamLines = "   \n  "
        #expect(opts.x265Params == "")

        // Custom parameters persist across preset changes.
        opts.x265ParamLines = "aq-mode=2\nno-sao=1"
        #expect(opts.x265Params == "aq-mode=2:no-sao=1")
        opts.effectivePreset = .fast
        #expect(opts.x265Params == "aq-mode=2:no-sao=1")
    }

    @Test("AppKit MainWindowController and SettingsWindowController instantiate cleanly across locales")
    func appKitWindowControllersInstantiationAndRelocalization() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let mainWC = MainWindowController(store: store)
        defer { mainWC.cleanupObservers() }

        let queueVC = mainWC.mainSplitViewController.workspaceSplitViewController.queueViewController
        #expect(queueVC.tableView.tableColumns.count == 8)
        #expect(queueVC.tableView.rowHeight == 36)
        #expect(queueVC.tableView.usesAutomaticRowHeights == false)

        let settingsWC = SettingsWindowController(store: store)
        defer { settingsWC.cleanupObservers() }
        settingsWC.flushPendingEdits()

        // Switch live locale and verify column headers update immediately without restart.
        store.setLanguage(.jaJP)
        #expect(queueVC.tableView.tableColumns[1].title == store.localization.gui("COLUMN_NAME"))
        store.setLanguage(.zhCN)
        #expect(queueVC.tableView.tableColumns[1].title == store.localization.gui("COLUMN_NAME"))
    }

    @Test("Opening and flushing Settings before visiting Output/Video tabs preserves outputDirectory and x265Params")
    func settingsUnloadedTabsDoNotCorruptPreferences() throws {
        // Case A: custom outputDirectory + default x265Params == nil
        let (storeA, rootA) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: rootA) }
        storeA.setOutputDirectory("/tmp/CharlotteCustomOutputDir")
        #expect(storeA.settings.options.x265Params == nil)

        let settingsA = SettingsWindowController(store: storeA)
        defer { settingsA.cleanupObservers() }
        settingsA.flushPendingEdits()
        #expect(storeA.settings.outputDirectory == "/tmp/CharlotteCustomOutputDir")
        #expect(storeA.settings.options.x265Params == nil)

        // Case B: custom outputDirectory + custom x265Params
        let (storeB, rootB) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: rootB) }
        storeB.setOutputDirectory("/tmp/CharlotteCustomOutputDir2")
        storeB.updateSettings { $0.options.x265Params = "aq-mode=2:no-sao=1" }

        let settingsB = SettingsWindowController(store: storeB)
        defer { settingsB.cleanupObservers() }
        settingsB.flushPendingEdits()
        #expect(storeB.settings.outputDirectory == "/tmp/CharlotteCustomOutputDir2")
        #expect(storeB.settings.options.x265Params == "aq-mode=2:no-sao=1")
    }

    @Test("Sheets enforce single-shot completion callbacks (preventing double-resume crashes)")
    func sheetsEnforceSingleShotCompletion() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let dummyURL = root.appendingPathComponent("Cs_Test.usm")
        let item = QueueItem(url: dummyURL, sizeBytes: 128)

        var keyCallbackCount = 0
        let keySheet = ManualKeySheetController(item: item, localization: store.localization) { _ in
            keyCallbackCount += 1
        }
        keySheet.dismiss(with: "12345")
        keySheet.dismiss(with: nil)
        #expect(keyCallbackCount == 1)

        if let manager = store.assetManager, let manifest = store.cardsManifest {
            var assetCallbackCount = 0
            let assetSheet = AssetDownloadSheetController(
                assetManager: manager,
                manifest: manifest,
                localization: store.localization,
                matchingStems: ["Cs_ZD_AQ703703_BCM"],
                allowContinueWithoutCards: true
            ) { _ in
                assetCallbackCount += 1
            }
            assetSheet.finish(with: .proceedWithCards)
            assetSheet.finish(with: .cancel)
            #expect(assetCallbackCount == 1)
        }
    }

    @Test("MainStore handles duplicate basenames, async preflight re-entrancy, and in-place visibleItems sync")
    func mainStoreDuplicatesPreflightAndVisibleSync() async throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let urlsA = try makeDummyUSMs(in: dirA, names: ["Cs_Dup.usm"])
        let urlsB = try makeDummyUSMs(in: dirB, names: ["Cs_Dup.usm", "Cs_Unique.usm"])

        // Duplicate basename in a second directory must be safely skipped without trapping.
        let added = store.addURLs(urlsA + urlsB, autoProbe: false)
        #expect(added.count == 2)
        #expect(store.allItems.count == 2)

        // Verify in-place visibleItems sync on .jobStart, .progress, and skipCurrentFile.
        store.beginJobRun(activity: .converting, targets: added)
        store.handleEngineEvent(.jobStart(file: "Cs_Dup.usm", stem: "Cs_Dup"))
        store.handleEngineEvent(.progress(stage: EngineStage.ffmpeg.rawValue, current: 25, total: 100))
        let visAfterProgress = try #require(store.visibleItems.first { $0.fileName == "Cs_Dup.usm" })
        #expect(visAfterProgress.status == .running)
        #expect(visAfterProgress.progress == 0.25)
        #expect(visAfterProgress.hasProgress == true)

        store.skipCurrentFile()
        let visAfterSkip = try #require(store.visibleItems.first { $0.fileName == "Cs_Dup.usm" })
        #expect(visAfterSkip.detail == store.localization.gui("SKIPPING_DETAIL"))

        // Clean up active run state and verify async preflight lock + onBeforeStartRun flush.
        // Use a supported card stem in an isolated temp data directory so card preflight always triggers
        // deterministically regardless of whether Genshin Impact fonts exist on the host machine.
        let (store2, root2) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root2) }
        let urls2 = try makeDummyUSMs(in: root2.appendingPathComponent("u"), names: ["Cs_ZD_AQ703703_BCM_Girl.usm"])
        _ = store2.addURLs(urls2, autoProbe: false)

        var flushCount = 0
        store2.onBeforeStartRun = { flushCount += 1 }

        var cardPreflightInvocations = 0
        store2.onCardAssetsRequired = { stems in
            cardPreflightInvocations += 1
            #expect(stems == ["Cs_ZD_AQ703703_BCM"])
            // While inside async preflight, canRunEngine MUST be false (blocking re-entrant startConversion).
            #expect(store2.isPreflighting == true)
            #expect(store2.isBusy == true)
            #expect(store2.canRunEngine == false)
            store2.startConversion()
            return .cancel
        }

        store2.startConversion()
        // Wait briefly for the MainActor preflight task to settle.
        for _ in 0..<50 where store2.isBusy {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(flushCount == 1)
        #expect(cardPreflightInvocations == 1)
        #expect(store2.isPreflighting == false)
        #expect(store2.canRunEngine == true)
    }

    @Test("UpdateChecker parses app semver tags, ignores deps-* tags, and evaluates releases accurately")
    func updateCheckerSemverFilteringAndEvaluation() {
        // Strict app semver tag parsing (excludes non-app dependency tags).
        #expect(UpdateChecker.parseAppReleaseTag("3.0.2") == AppReleaseVersion(major: 3, minor: 0, patch: 2))
        #expect(UpdateChecker.parseAppReleaseTag("v3.1.0") == AppReleaseVersion(major: 3, minor: 1, patch: 0))
        #expect(
            UpdateChecker.parseAppReleaseTag("v3.1.0-beta.2")
                == AppReleaseVersion(major: 3, minor: 1, patch: 0, prerelease: ["beta", "2"])
        )
        #expect(UpdateChecker.parseAppReleaseTag("deps-2026.12.31") == nil)
        #expect(UpdateChecker.parseAppReleaseTag("nightly") == nil)
        #expect(UpdateChecker.parseAppReleaseTag("v3.0") == nil)
        #expect(UpdateChecker.parseAppReleaseTag("v3.1.0-beta..1") == nil)

        // SemVer 2.0.0 comparison rules.
        #expect(UpdateChecker.isNewerVersion("v3.1.0", than: "3.0.2") == true)
        #expect(UpdateChecker.isNewerVersion("v3.0.2", than: "3.0.2") == false)
        #expect(UpdateChecker.isNewerVersion("v3.0.1", than: "3.0.2") == false)
        #expect(UpdateChecker.isNewerVersion("v3.1.0", than: "3.1.0-beta.1") == true)
        #expect(UpdateChecker.isNewerVersion("v3.1.0-beta.10", than: "3.1.0-beta.2") == true)
        #expect(UpdateChecker.isNewerVersion("deps-2026.12.31", than: "3.0.2") == false)

        // Empty or dependency-only releases -> .noPublishedReleases.
        #expect(UpdateChecker.evaluateReleases([], currentVersion: "3.0.2") == .noPublishedReleases(currentVersion: "3.0.2"))

        let depsOnly = [
            GitHubRelease(tagName: "deps-2026.12.31", name: "Deps", body: nil, htmlURL: "https://example.com/deps", draft: false, publishedAt: nil),
            GitHubRelease(tagName: "v3.9.0", name: "Draft", body: nil, htmlURL: "https://example.com/draft", draft: true, publishedAt: nil),
        ]
        #expect(UpdateChecker.evaluateReleases(depsOnly, currentVersion: "3.0.2") == .noPublishedReleases(currentVersion: "3.0.2"))

        // Matching current version -> .upToDate.
        let sameVersion = [
            GitHubRelease(tagName: "deps-2026.12.31", name: "Deps", body: nil, htmlURL: "https://example.com/deps", draft: false, publishedAt: nil),
            GitHubRelease(tagName: "v3.0.2", name: "Charlotte 3.0.2", body: nil, htmlURL: "https://example.com/302", draft: false, publishedAt: nil),
        ]
        #expect(UpdateChecker.evaluateReleases(sameVersion, currentVersion: "3.0.2") == .upToDate(currentVersion: "3.0.2"))

        // Newer release available -> .updateAvailable.
        let newerRelease = GitHubRelease(
            tagName: "v3.1.0",
            name: "Charlotte 3.1.0",
            body: "Release notes",
            htmlURL: "https://github.com/HongyuS/charlotte-macos/releases/tag/v3.1.0",
            draft: false,
            publishedAt: "2027-01-01T00:00:00Z"
        )
        let mixed = sameVersion + [newerRelease]
        #expect(
            UpdateChecker.evaluateReleases(mixed, currentVersion: "3.0.2")
                == .updateAvailable(latest: newerRelease, currentVersion: "3.0.2")
        )
    }

    @Test("MainStore persists multiple CN and Global manual game directories across reloads and rejects invalid folders")
    func mainStoreMultiDirectoryManualGamePersistence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-multigame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = CharlottePaths(
            dataDirectory: tempRoot.appendingPathComponent("data", isDirectory: true),
            cacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true)
        )
        let defaultsSuite = UserDefaults(suiteName: "charlotte.multigame.\(UUID().uuidString)")!

        // Build isolated mock CN, Global, and non-Genshin folders.
        let cnRoot = tempRoot.appendingPathComponent("CN_Game", isDirectory: true)
        let globalRoot = tempRoot.appendingPathComponent("OS_Game", isDirectory: true)
        let invalidRoot = tempRoot.appendingPathComponent("OtherGame", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cnRoot.appendingPathComponent("YuanShen_Data", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: globalRoot.appendingPathComponent("GenshinImpact_Data", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: invalidRoot.appendingPathComponent("StarRail_Data", isDirectory: true),
            withIntermediateDirectories: true
        )

        let store = MainStore(
            paths: paths,
            localization: LocalizationStore(initialLocale: .enUS),
            enableGPU: false,
            autoSyncSubtitles: false,
            appearanceDefaults: defaultsSuite
        )

        let result = store.addManualGameDirectories([cnRoot, globalRoot, invalidRoot])
        #expect(result.added.count == 2)
        #expect(Set(result.added.map(\.region)) == [.cn, .global])
        #expect(result.invalid == [invalidRoot])
        #expect(store.manualGameDirectories.count == 2)

        let canonicalCN = CharlotteFileOps.canonicalURL(for: cnRoot).path
        let canonicalGlobal = CharlotteFileOps.canonicalURL(for: globalRoot).path
        #expect(Set(store.manualGameDirectories) == [canonicalCN, canonicalGlobal])

        // Re-adding an existing valid folder deduplicates without reporting it invalid.
        let duplicateResult = store.addManualGameDirectories([cnRoot])
        #expect(duplicateResult.added.isEmpty)
        #expect(duplicateResult.invalid.isEmpty)
        #expect(store.manualGameDirectories.count == 2)

        // Reload a fresh MainStore from the same paths and confirm persistence across launches.
        let reloaded = MainStore(
            paths: paths,
            enableGPU: false,
            autoSyncSubtitles: false,
            appearanceDefaults: defaultsSuite
        )
        #expect(Set(reloaded.manualGameDirectories) == [canonicalCN, canonicalGlobal])
        reloaded.refreshGameDiscovery()
        let manualDiscovered = reloaded.discoveredInstalls.filter(\.isManual)
        let manualPaths = Set(manualDiscovered.map { CharlotteFileOps.canonicalURL(for: $0.gameDirectory).path })
        #expect(manualPaths.contains(canonicalCN))
        #expect(manualPaths.contains(canonicalGlobal))

        // Removing CN persists only Global.
        reloaded.removeManualGameDirectory(canonicalCN)
        #expect(reloaded.manualGameDirectories == [canonicalGlobal])

        let reloadedAfterRemove = MainStore(
            paths: paths,
            enableGPU: false,
            autoSyncSubtitles: false,
            appearanceDefaults: defaultsSuite
        )
        #expect(reloadedAfterRemove.manualGameDirectories == [canonicalGlobal])
    }

    @Test("MainStore syncs AppleLanguages and QueueItem matches localized status and key labels")
    func localizedSearchAndAppleLanguagesSync() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-loc-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = CharlottePaths(
            dataDirectory: tempRoot.appendingPathComponent("data", isDirectory: true),
            cacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true)
        )
        let suiteName = "charlotte.loc.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MainStore(
            paths: paths,
            localization: LocalizationStore(initialLocale: .enUS),
            enableGPU: false,
            autoSyncSubtitles: false,
            appearanceDefaults: defaults
        )

        store.setLanguage(.zhCN)
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["zh-Hans"])
        store.setLanguage(.zhTW)
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["zh-Hant"])
        store.setLanguage(.jaJP)
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["ja"])
        store.setLanguage(.zhCN)

        var item = QueueItem(url: tempRoot.appendingPathComponent("Cs_Test.usm"), sizeBytes: 100)
        item.status = .notEncoded
        item.keyState = .missing

        #expect(item.matches(searchText: store.localization.gui("STATUS_NOT_ENCODED"), scope: .all, localization: store.localization))
        #expect(item.matches(searchText: store.localization.gui("MAC_QUEUE_KEY_MISSING"), scope: .all, localization: store.localization))
        #expect(item.matches(searchText: "not encoded", scope: .all, localization: store.localization))
        #expect(item.matches(searchText: "missing", scope: .all, localization: store.localization))
    }

    @Test("MainWindowController validates toolbar items while running and keeps toggleInspector enabled")
    func mainWindowControllerToolbarValidationAndInspectorReliability() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: ["Cs_ToolbarTest.usm"])
        let added = store.addURLs(urls, autoProbe: false)

        let mainWC = MainWindowController(store: store)
        defer { mainWC.cleanupObservers() }

        let window = try #require(mainWC.window)
        let toolbar = try #require(window.toolbar)
        let validator = try #require(mainWC as AnyObject as? any NSToolbarItemValidation)

        let openFolderItem = try #require(
            toolbar.items.first { $0.action == #selector(MainWindowController.openFolder(_:)) }
        )
        let addFilesItem = try #require(
            toolbar.items.first { $0.action == #selector(MainWindowController.addFiles(_:)) }
        )
        let loadFromGameItem = try #require(
            toolbar.items.first { $0.action == #selector(MainWindowController.loadFromGame(_:)) }
        )
        let toggleInspectorItem = try #require(
            toolbar.items.first { $0.itemIdentifier == .toggleInspector }
        )

        // Idle: file/queue input toolbar buttons enabled and ordered Load from Game -> Open Folder -> Add Files.
        let leadingOrder = toolbar.items.prefix(3).map(\.action)
        #expect(leadingOrder == [
            #selector(MainWindowController.loadFromGame(_:)),
            #selector(MainWindowController.openFolder(_:)),
            #selector(MainWindowController.addFiles(_:)),
        ])
        #expect(validator.validateToolbarItem(openFolderItem) == true)
        #expect(validator.validateToolbarItem(addFilesItem) == true)
        #expect(validator.validateToolbarItem(loadFromGameItem) == true)

        // Active batch: openFolder, addFiles, loadFromGame MUST be disabled even after validateVisibleItems().
        store.beginJobRun(activity: .converting, targets: added)
        toolbar.validateVisibleItems()
        #expect(validator.validateToolbarItem(openFolderItem) == false)
        #expect(validator.validateToolbarItem(addFilesItem) == false)
        #expect(validator.validateToolbarItem(loadFromGameItem) == false)
        #expect(openFolderItem.isEnabled == false)
        #expect(addFilesItem.isEnabled == false)
        #expect(loadFromGameItem.isEnabled == false)

        // Inspector toggle MUST remain enabled even while running AND when firstResponder is NSWindow!
        #expect(window.contentViewController === mainWC.mainSplitViewController)
        window.makeFirstResponder(window)
        toolbar.validateVisibleItems()
        toggleInspectorItem.validate()
        #expect(toggleInspectorItem.isEnabled == true)
        #expect(validator.validateToolbarItem(toggleInspectorItem) == true)
    }

    @Test("SettingsWindowController builds 4 HIG tabs and live-reapplies localization across all tabs")
    func settingsWindowControllerFourTabsAndLiveRelocalization() throws {
        let (store, root) = try makeIsolatedStore(initialLocale: .enUS)
        defer { try? FileManager.default.removeItem(at: root) }

        let settingsWC = SettingsWindowController(store: store)
        defer { settingsWC.cleanupObservers() }

        let tabVC = settingsWC.tabController
        #expect(tabVC.tabViewItems.count == 4)

        // Visit every tab so all 4 tab view hierarchies instantiate and lay out cleanly.
        for tabIndex in 0..<4 {
            tabVC.selectedTabViewItemIndex = tabIndex
            tabVC.tabViewItems[tabIndex].viewController?.view.layoutSubtreeIfNeeded()
        }

        // Verify live locale switching updates window title and all 4 tab labels immediately.
        for locale in [SupportedLocale.zhCN, .jaJP, .ruRU, .enUS] {
            store.setLanguage(locale)
            let loc = store.localization
            #expect(settingsWC.window?.title == loc.gui("SETTINGS_TITLE"))
            #expect(tabVC.tabViewItems[0].label == loc.gui("MAC_SETTINGS_TAB_GENERAL"))
            #expect(tabVC.tabViewItems[1].label == loc.gui("MAC_SETTINGS_TAB_GAME_ASSETS"))
            #expect(tabVC.tabViewItems[2].label == loc.gui("MAC_SETTINGS_TAB_OUTPUT_MKV"))
            #expect(tabVC.tabViewItems[3].label == loc.gui("MAC_SETTINGS_TAB_VIDEO_ENCODING"))
        }

        // Exercise Video & Encoding dynamic visibility transitions (lossless -> libx265 -> VideoToolbox -> lossless).
        tabVC.selectedTabViewItemIndex = 3
        store.updateSettings {
            $0.options.applyRestoration = true
            $0.options.upscaleHeight = 1440
            $0.options.encoderMode = .libx265
        }
        let x265Height = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0

        store.updateSettings {
            $0.options.encoderMode = .videoToolboxFast
        }
        let vtHeight = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0

        // Collapsing Preset + x265 Parameters under VideoToolbox should shrink the Video tab cleanly.
        #expect(vtHeight < x265Height)

        settingsWC.flushPendingEdits()
        #expect(store.settings.options.encoderMode == .videoToolboxFast)
        #expect(store.settings.options.upscaleHeight == 1440)

        // Switching back to 1080p hides Luma Model, Chroma Upscaling, and Precision rows and shrinks window height.
        store.updateSettings {
            $0.options.upscaleModel = .r16f96
            $0.options.chromaUpscaleMode = .artcnnR8F64Chroma
            $0.options.upscaleHeight = 2160
        }
        let upscaledHeight = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0

        store.updateSettings {
            $0.options.upscaleHeight = nil
        }
        let sourceResHeight = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0
        #expect(sourceResHeight < upscaledHeight)
        #expect(store.settings.options.upscaleModel == .r16f96)
        #expect(store.settings.options.chromaUpscaleMode == .artcnnR8F64Chroma)
    }

    @Test("One-click video quality presets sync across Settings disclosure and main window footer popup")
    func oneClickVideoPresetsAndFooterPopupSync() throws {
        let (store, root) = try makeIsolatedStore(initialLocale: .enUS)
        defer { try? FileManager.default.removeItem(at: root) }

        let mainWC = MainWindowController(store: store)
        defer { mainWC.cleanupObservers() }

        let settingsWC = SettingsWindowController(store: store)
        defer { settingsWC.cleanupObservers() }

        var openedTab: SettingsTab?
        mainWC.onShowSettingsTab = { tab in
            openedTab = tab
            settingsWC.present(selectingTab: tab)
        }

        let footerVC = mainWC.mainSplitViewController.outputRunBarAccessoryController
        _ = footerVC.view
        let popup = footerVC.qualityPresetPopup

        // Factory default is Original (1080p lossless), pull-down mode avoids menu-width bloat and title flash,
        // and Settings Advanced disclosure starts collapsed.
        #expect(store.settings.options.videoQualityPreset == .originalLossless)
        #expect(popup.pullsDown == true)
        #expect(popup.usesItemFromMenu == false)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_ORIGINAL"))
        #expect(popup.menu?.items.first?.isHidden == false)
        #expect(popup.menu?.item(withTag: 0)?.state == .on)
        #expect(popup.menu?.item(withTag: 2)?.state == .off)
        #expect(settingsWC.isAdvancedVideoSectionExpanded == false)

        // Switching via Settings segmented control to Balanced 4K (index 2) updates store and footer pull-down immediately.
        settingsWC.present(selectingTab: .videoEncoding)
        #expect(settingsWC.tabController.selectedTabViewItemIndex == SettingsTab.videoEncoding.rawValue)
        let collapsedHeight = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0

        settingsWC.selectVideoQualityPresetSegment(2)
        #expect(store.settings.options.videoQualityPreset == .balanced4K)
        #expect(store.settings.options.upscaleModel == .r8f64)
        #expect(store.settings.options.chromaUpscaleMode == .artcnnR8F64Chroma)
        #expect(store.settings.options.encoderMode == .libx265)
        #expect(store.settings.options.effectivePreset == .medium)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_BALANCED_4K"))
        #expect(popup.menu?.items.first?.isHidden == false)
        #expect(popup.menu?.item(withTag: 2)?.state == .on)
        #expect(popup.menu?.item(withTag: 0)?.state == .off)

        // Expanding Advanced disclosure grows Settings window cleanly; collapsing shrinks it back.
        settingsWC.setAdvancedVideoSectionExpanded(true)
        #expect(settingsWC.isAdvancedVideoSectionExpanded == true)
        let expandedHeight = settingsWC.window?.contentRect(forFrameRect: settingsWC.window?.frame ?? .zero).height ?? 0
        #expect(expandedHeight > collapsedHeight)

        settingsWC.setAdvancedVideoSectionExpanded(false)
        #expect(settingsWC.isAdvancedVideoSectionExpanded == false)

        // Selecting Archival 4K (tag 3) from footer pull-down updates store cleanly (retains x265 slow).
        let menuForArchival = try #require(popup.menu)
        let archivalIdx = menuForArchival.indexOfItem(withTag: 3)
        #expect(archivalIdx >= 0)
        menuForArchival.performActionForItem(at: archivalIdx)
        #expect(store.settings.options.videoQualityPreset == .archival4K)
        #expect(store.settings.options.upscaleModel == .r16f96)
        #expect(store.settings.options.chromaUpscaleMode == .artcnnR8F64Chroma)
        #expect(store.settings.options.effectivePreset == .slow)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_ARCHIVAL_4K"))
        #expect(popup.menu?.item(withTag: 3)?.state == .on)
        #expect(popup.menu?.items.first?.isHidden == false)

        // Clicking "Video & Encoding Settings…" (tag 99) opens tab without mutating button title or active checkmark.
        let menuForSettings = try #require(popup.menu)
        let openSettingsIdx = menuForSettings.indexOfItem(withTag: 99)
        #expect(openSettingsIdx >= 0)
        menuForSettings.performActionForItem(at: openSettingsIdx)
        #expect(openedTab == .videoEncoding)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_ARCHIVAL_4K"))
        #expect(popup.menu?.item(withTag: 3)?.state == .on)
        #expect(popup.menu?.item(withTag: 99)?.state == .off)

        // Verify compact pull-down width in zh-CN (sized to active title "均衡 4K", NOT "视频与编码设置…").
        store.setLanguage(.zhCN)
        settingsWC.selectVideoQualityPresetSegment(2)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_BALANCED_4K"))
        #expect(popup.intrinsicContentSize.width < 115)
        #expect(popup.menu?.items.first?.isHidden == false)

        // Customizing a parameter switches footer pull-down to Custom (tag 4) and live-relocalizes cleanly.
        store.updateSettings { $0.options.upscalePrecision = .fp16 }
        #expect(store.settings.options.videoQualityPreset == .custom)
        #expect(popup.title == store.localization.gui("MAC_VIDEO_PRESET_CUSTOM"))
        #expect(popup.menu?.item(withTag: 4)?.state == .on)
        #expect(popup.menu?.item(withTag: 2)?.title == store.localization.gui("MAC_VIDEO_PRESET_BALANCED_4K"))

        // While running a batch, footer preset pull-down MUST be disabled.
        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: ["Cs_PresetBusy.usm"])
        let added = store.addURLs(urls, autoProbe: false)
        store.beginJobRun(activity: .converting, targets: added)
        #expect(popup.isEnabled == false)
    }

    @Test("QueueViewController hides empty table chrome and distinguishes empty queue vs empty filter states")
    func queueEmptyCanvasAndFilterEmptyState() throws {
        let (store, root) = try makeIsolatedStore(initialLocale: .zhCN)
        defer { try? FileManager.default.removeItem(at: root) }

        let mainWC = MainWindowController(store: store)
        defer { mainWC.cleanupObservers() }

        let queueVC = mainWC.mainSplitViewController.workspaceSplitViewController.queueViewController
        _ = queueVC.view

        // 1. Empty queue: table scroll view (header + grid) is hidden; full-canvas empty state is visible.
        #expect(queueVC.isTableHiddenForEmptyQueue == true)
        #expect(queueVC.isEmptyQueueStateVisible == true)
        #expect(queueVC.isEmptyFilterStateVisible == false)

        // Verify clean non-glass large capsule styling, flush primary/secondary edge alignment,
        // and right-aligned Size column header matching right-aligned size values.
        let sizeColIdx = queueVC.tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("size"))
        #expect(sizeColIdx >= 0)
        #expect(queueVC.tableView.tableColumns[sizeColIdx].headerCell.alignment == .right)

        let mockGameRoot = root.appendingPathComponent("MockCNGame", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mockGameRoot.appendingPathComponent("YuanShen_Data", isDirectory: true),
            withIntermediateDirectories: true
        )
        _ = store.addManualGameDirectories([mockGameRoot])

        queueVC.view.setFrameSize(NSSize(width: 720, height: 420))
        queueVC.view.layoutSubtreeIfNeeded()
        #expect(queueVC.emptyLoadFromGameButton.isHidden == false)
        #expect(queueVC.emptyLoadFromGameButton.bezelStyle == .push)
        #expect(queueVC.emptyLoadFromGameButton.borderShape == .capsule)
        #expect(queueVC.emptyLoadFromGameButton.controlSize == .large)
        #expect(queueVC.emptyOpenFolderButton.bezelStyle == .push)
        #expect(queueVC.emptyOpenFolderButton.borderShape == .capsule)
        #expect(queueVC.emptyOpenFolderButton.controlSize == .large)
        #expect(queueVC.emptyAddFilesButton.bezelStyle == .push)
        #expect(queueVC.emptyAddFilesButton.borderShape == .capsule)
        #expect(queueVC.emptyAddFilesButton.controlSize == .large)
        #expect(queueVC.emptyOpenFolderButton.frame.width >= 128)
        #expect(abs(queueVC.emptyOpenFolderButton.frame.width - queueVC.emptyAddFilesButton.frame.width) < 1.0)
        let secondaryPairWidth = queueVC.emptyOpenFolderButton.frame.width + 10 + queueVC.emptyAddFilesButton.frame.width
        #expect(abs(queueVC.emptyLoadFromGameButton.frame.width - secondaryPairWidth) < 1.0)
        #expect(queueVC.emptyOpenFolderButton.frame.height >= 28)

        // 2. Adding a cutscene restores the table and hides both empty overlays.
        let urls = try makeDummyUSMs(in: root.appendingPathComponent("usm"), names: ["Cs_Visible_Alpha.usm"])
        _ = store.addURLs(urls, autoProbe: false)
        #expect(queueVC.isTableHiddenForEmptyQueue == false)
        #expect(queueVC.isEmptyQueueStateVisible == false)
        #expect(queueVC.isEmptyFilterStateVisible == false)

        // 3. Filtering down to 0 matches keeps the table visible (without ghost gridlines) and shows empty-filter state.
        store.setFilter(searchText: "nonexistent-query-xyz")
        #expect(queueVC.isTableHiddenForEmptyQueue == false)
        #expect(queueVC.isEmptyQueueStateVisible == false)
        #expect(queueVC.isEmptyFilterStateVisible == true)

        // Clicking Clear Filter restores visible rows cleanly.
        queueVC.emptyClearFilterButton.performClick(nil)
        #expect(store.visibleItems.count == 1)
        #expect(queueVC.isEmptyFilterStateVisible == false)
    }

    @Test("SettingsWindowController keeps tabView and pane bounds aligned across tall-to-short toolbar switches")
    func settingsToolbarTabSwitchingPreservesVisiblePaneFrame() throws {
        let (store, root) = try makeIsolatedStore(initialLocale: .zhCN)
        defer { try? FileManager.default.removeItem(at: root) }

        store.updateSettings { $0.options.apply(.balanced4K) }

        let settingsWC = SettingsWindowController(store: store)
        defer {
            settingsWC.window?.close()
            settingsWC.cleanupObservers()
        }

        // Open directly to Video & Encoding (Tab 3) with Advanced expanded (tallest state).
        settingsWC.present(selectingTab: .videoEncoding)
        settingsWC.setAdvancedVideoSectionExpanded(true)

        let window = try #require(settingsWC.window)
        let tabVC = settingsWC.tabController
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // Switch via the real NSToolbarItem action across all tabs: Video (3) -> General (0) -> Game (1) -> General (0) -> Output (2) -> General (0).
        let toolbarItems = try #require(window.toolbar?.items)
        #expect(toolbarItems.count == 4)

        for targetIndex in [0, 1, 0, 2, 0] {
            let item = toolbarItems[targetIndex]
            let action = try #require(item.action)
            NSApp.sendAction(action, to: item.target, from: item)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))

            #expect(tabVC.selectedTabViewItemIndex == targetIndex)
            let contentSize = window.contentRect(forFrameRect: window.frame).size
            let activeVC = try #require(tabVC.tabViewItems[targetIndex].viewController)
            let paneRectInWindow = activeVC.view.convert(activeVC.view.bounds, to: nil)

            #expect(abs(tabVC.tabView.frame.height - contentSize.height) < 1.5)
            #expect(abs(paneRectInWindow.origin.y) < 1.5)
            #expect(abs(paneRectInWindow.height - contentSize.height) < 1.5)
        }
    }
}
