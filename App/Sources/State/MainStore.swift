// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteGPU
import CharlotteMedia
import CharlotteResources
import Foundation

/// Action scope displayed by the primary Run button based on decoupled checkboxes and live filtering.
public enum RunButtonScope: Equatable, Sendable {
    case checked(count: Int)
    case matching(count: Int)
    case all(count: Int)
    case empty
}

/// Active engine operation mode.
public enum EngineActivity: Equatable, Sendable {
    case idle
    case probing
    case converting
    case cracking
}

/// Single authoritative `@MainActor` desktop application state coordinating the Queue, Inspector,
/// Log drawer, Settings, on-demand Assets, Wine Game Discovery, and `CutsceneEngine`.
@MainActor
public final class MainStore {
    // MARK: - Core Services

    public let paths: CharlottePaths
    public let settingsStore: SettingsStore
    public let localization: LocalizationStore
    public let keysDatabase: KeysDatabase
    public let subtitleSyncManager: SubtitleSyncManager
    public let recoveredKeysStore: RecoveredKeysStore
    public let assetManager: AssetManager?
    public let cardsManifest: CardsManifest?
    public let ffmpegRunner: FFmpegRunner
    public let gpuProcessor: CharlotteGPUVideoProcessor?
    public let dockProgress: DockProgressController

    /// Deferred live packet capture extension point (`nil` when capture module is not registered).
    public var captureProvider: (any CaptureFeatureProviding)?

    public private(set) var engine: CutsceneEngine
    public private(set) var fontManager: FontManager

    // MARK: - Persisted Preferences & Discovery

    public private(set) var settings: CharlotteSettings
    public private(set) var appearance: AppAppearance
    public private(set) var discoveredGameInstalls: [DiscoveredGameInstall] = []

    /// Alias for `discoveredGameInstalls` containing both auto-detected and manual installations.
    public var discoveredInstalls: [DiscoveredGameInstall] {
        discoveredGameInstalls
    }

    /// Persisted user-added Genshin Impact game directories (`settings.manualGameDirectories`).
    public var manualGameDirectories: [String] {
        settings.manualGameDirectories
    }

    /// Backward-compatible single-directory accessor mapped to the first persisted manual directory.
    public var explicitGameDirectory: URL? {
        settings.manualGameDirectories.first.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private let autoSyncSubtitles: Bool
    private let userDefaults: UserDefaults

    // MARK: - Queue State (STRICTLY DECOUPLED Selection vs Batch Checkmarks)

    public private(set) var allItems: [QueueItem] = []
    public private(set) var visibleItems: [QueueItem] = []
    /// Inspector focus & Edit selection (`NSTableView.selectedRowIndexes`). NEVER mutates `isChecked`!
    public private(set) var selectedItemIDs: Set<UUID> = []
    public private(set) var filterSearchText: String = ""
    public private(set) var filterScope: QueueFilterScope = .all
    public private(set) var sortKey: QueueSortKey = .name
    public private(set) var sortAscending: Bool = true

    // MARK: - Run & Log State

    public private(set) var activity: EngineActivity = .idle
    public private(set) var isPreflighting: Bool = false
    public private(set) var isStopping: Bool = false
    public private(set) var currentJobFileName: String?
    public private(set) var activeRunHadFailure: Bool = false
    public private(set) var activeRunTotalJobs: Int = 0
    public private(set) var activeRunCompletedJobs: Int = 0
    public private(set) var unreadLogWarningOrError: Bool = false
    public private(set) var logBuffer = LogBuffer(capacity: LogBuffer.defaultCapacity)

    private var activeTask: Task<Void, Never>?
    private var activeEngine: CutsceneEngine?
    private var activeItemIDByFileName: [String: UUID] = [:]
    private var activeRunIDs: [UUID] = []
    private var lastAnchorCheckedID: UUID?

    // MARK: - Observer Callbacks (Lightweight AppKit Pub/Sub)

    private var queueObservers: [UUID: () -> Void] = [:]
    private var selectionObservers: [UUID: () -> Void] = [:]
    private var progressObservers: [UUID: (UUID, Double, JobStatus, String?) -> Void] = [:]
    private var probeRowObservers: [UUID: (Set<UUID>) -> Void] = [:]
    private var logObservers: [UUID: (LogEntry) -> Void] = [:]
    private var logClearObservers: [UUID: () -> Void] = [:]
    private var runStateObservers: [UUID: () -> Void] = [:]
    private var settingsObservers: [UUID: () -> Void] = [:]
    private var localeObservers: [UUID: (SupportedLocale) -> Void] = [:]
    private var gameDiscoveryObservers: [UUID: () -> Void] = [:]

    /// Hook invoked synchronously before snapshotting `settings.options` for a conversion run,
    /// allowing open modeless Settings / Output fields to flush pending edits.
    public var onBeforeStartRun: (() -> Void)?
    /// Optional pre-run hook invoked when queued stems require missing `cards/data/*` assets.
    /// Returns `true` to continue with cards (or after download), `false` to cancel the run,
    /// or `nil` to continue with `effectCards = false`.
    public var onCardAssetsRequired: ((_ matchingStems: [String]) async -> CardAssetPreflightDecision)?
    /// Optional pre-run hook invoked when required Genshin game fonts are missing and warnings enabled.
    /// Returns `true` to continue, `false` to cancel.
    public var onMissingFontsWarning: ((_ missingFonts: Set<GameFontKind>) async -> Bool)?

    public enum CardAssetPreflightDecision: Sendable, Equatable {
        case proceedWithCards
        case proceedWithoutCards
        case cancel
    }

    // MARK: - Init

    public init(
        paths: CharlottePaths = .resolve(),
        settingsStore: SettingsStore? = nil,
        localization: LocalizationStore? = nil,
        assetManager: AssetManager? = nil,
        ffmpegRunner: FFmpegRunner = FFmpegRunner(),
        enableGPU: Bool = true,
        autoSyncSubtitles: Bool = true,
        appearanceDefaults: UserDefaults = .standard
    ) {
        self.paths = paths
        let resolvedSettingsStore = settingsStore ?? SettingsStore(paths: paths)
        self.settingsStore = resolvedSettingsStore
        self.autoSyncSubtitles = autoSyncSubtitles
        self.userDefaults = appearanceDefaults

        let loadResult = resolvedSettingsStore.load()
        self.settings = loadResult.settings
        self.appearance = AppAppearance.load(from: appearanceDefaults)

        let resolvedLocalization = localization ?? LocalizationStore(initialLocale: loadResult.settings.language)
        self.localization = resolvedLocalization

        self.keysDatabase = KeysDatabase(paths: paths)
        self.subtitleSyncManager = SubtitleSyncManager(paths: paths)
        self.recoveredKeysStore = RecoveredKeysStore(paths: paths)
        self.ffmpegRunner = ffmpegRunner
        self.dockProgress = DockProgressController()

        let resolvedManifest = try? CardsManifest.loadBundled()
        self.cardsManifest = resolvedManifest
        if let providedAssetManager = assetManager {
            self.assetManager = providedAssetManager
        } else {
            self.assetManager = try? AssetManager(paths: paths, manifest: resolvedManifest)
        }

        if enableGPU, let ctx = try? GPUContext() {
            self.gpuProcessor = CharlotteGPUVideoProcessor(gpuContext: ctx, ffmpegRunner: ffmpegRunner)
        } else {
            self.gpuProcessor = nil
        }

        let discoveryConfig = WineGameDiscovery.Configuration(
            explicitGameDirectories: loadResult.settings.manualGameDirectories.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
        )
        let discovery = WineGameDiscovery(configuration: discoveryConfig)
        self.fontManager = FontManager(paths: paths, gameDiscovery: discovery)
        self.engine = CutsceneEngine(
            paths: paths,
            keysDatabase: self.keysDatabase,
            subtitleSyncManager: self.subtitleSyncManager,
            fontManager: self.fontManager,
            ffmpegRunner: ffmpegRunner,
            videoProcessor: self.gpuProcessor,
            recoveredKeysStore: self.recoveredKeysStore,
            localization: resolvedLocalization,
            autoSyncSubtitles: autoSyncSubtitles
        )

        if let loadError = loadResult.loadError {
            appendLog(
                level: .warning,
                message: resolvedLocalization.gui("SETTINGS_UNREADABLE_LOG", values: [
                    "path": resolvedSettingsStore.fileURL.path,
                    "error": loadError,
                ])
            )
        }
        if loadResult.didResetEncodeOptions {
            try? resolvedSettingsStore.save(self.settings)
        }
    }

    // MARK: - Observer Registration

    @discardableResult
    public func observeQueue(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        queueObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeSelection(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        selectionObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeProgress(_ handler: @escaping (UUID, Double, JobStatus, String?) -> Void) -> UUID {
        let id = UUID()
        progressObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeProbeRows(_ handler: @escaping (Set<UUID>) -> Void) -> UUID {
        let id = UUID()
        probeRowObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeLog(_ handler: @escaping (LogEntry) -> Void) -> UUID {
        let id = UUID()
        logObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeLogClear(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        logClearObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeRunState(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        runStateObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeSettings(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        settingsObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeLocale(_ handler: @escaping (SupportedLocale) -> Void) -> UUID {
        let id = UUID()
        localeObservers[id] = handler
        return id
    }

    @discardableResult
    public func observeGameDiscovery(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        gameDiscoveryObservers[id] = handler
        return id
    }

    public func removeObserver(_ id: UUID) {
        queueObservers.removeValue(forKey: id)
        selectionObservers.removeValue(forKey: id)
        progressObservers.removeValue(forKey: id)
        probeRowObservers.removeValue(forKey: id)
        logObservers.removeValue(forKey: id)
        logClearObservers.removeValue(forKey: id)
        runStateObservers.removeValue(forKey: id)
        settingsObservers.removeValue(forKey: id)
        localeObservers.removeValue(forKey: id)
        gameDiscoveryObservers.removeValue(forKey: id)
    }

    // MARK: - Computed Properties

    public var isBusy: Bool {
        activity != .idle || isPreflighting
    }

    public var isRunningJobs: Bool {
        activity == .converting || activity == .cracking
    }

    public var canRunEngine: Bool {
        activity == .idle && !isPreflighting
    }

    public var checkedItems: [QueueItem] {
        allItems.filter(\.isChecked)
    }

    public var checkedVisibleItems: [QueueItem] {
        visibleItems.filter(\.isChecked)
    }

    public var selectedItems: [QueueItem] {
        visibleItems.filter { selectedItemIDs.contains($0.id) }
    }

    public var failedItems: [QueueItem] {
        allItems.filter { $0.status == .error }
    }

    public var notEncodedItems: [QueueItem] {
        allItems.filter { $0.status == .notEncoded }
    }

    public var isFilterActive: Bool {
        !filterSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filterScope != .all
    }

    /// Resolves the exact batch target for the primary Run button using ONLY `isChecked` (never `selectedItemIDs`).
    public var primaryRunTargets: [QueueItem] {
        let checked = checkedItems
        if !checked.isEmpty {
            return checked
        }
        if isFilterActive {
            return visibleItems
        }
        return allItems
    }

    public var runButtonScope: RunButtonScope {
        let checkedCount = checkedItems.count
        if checkedCount > 0 {
            return .checked(count: checkedCount)
        }
        if isFilterActive {
            return visibleItems.isEmpty ? .empty : .matching(count: visibleItems.count)
        }
        return allItems.isEmpty ? .empty : .all(count: allItems.count)
    }

    public var resolvedOutputDirectoryURL: URL {
        CharlotteFormatters.resolvedOutputDirectory(from: settings.outputDirectory)
    }

    public var activeRunAggregateProgress: Double {
        guard !activeRunIDs.isEmpty else { return 0 }
        let byID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })
        var total = 0.0
        for id in activeRunIDs {
            if let item = byID[id] {
                switch item.status {
                case .done, .notEncoded, .skipped, .error, .cancelled:
                    total += 1.0
                case .running:
                    total += min(max(item.progress, 0.0), 1.0)
                case .pending, .queued:
                    break
                }
            }
        }
        return total / Double(activeRunIDs.count)
    }

    /// Tri-state checkbox value for the Column 0 header checkbox over currently visible rows.
    public var visibleCheckedHeaderState: NSControl.StateValue {
        guard !visibleItems.isEmpty else { return .off }
        let checkedCount = visibleItems.reduce(0) { $0 + ($1.isChecked ? 1 : 0) }
        if checkedCount == 0 { return .off }
        if checkedCount == visibleItems.count { return .on }
        return .mixed
    }

    // MARK: - Settings & Localization

    /// Maps a `SupportedLocale` to the corresponding `CFBundleLocalizations` BCP-47 tag
    /// stored in `AppleLanguages` so native macOS dialogs match on next launch.
    public static func appleLanguageTag(for locale: SupportedLocale) -> String {
        switch locale {
        case .enUS: "en"
        case .esES: "es"
        case .jaJP: "ja"
        case .koKR: "ko"
        case .ptPT: "pt"
        case .ruRU: "ru"
        case .zhCN: "zh-Hans"
        case .zhTW: "zh-Hant"
        }
    }

    public func updateSettings(_ mutate: (inout CharlotteSettings) -> Void) {
        let oldLanguage = settings.language
        mutate(&settings)
        persistSettings()
        if settings.language != oldLanguage {
            syncAppleLanguages(for: settings.language)
            localization.setLocale(settings.language)
            if isFilterActive {
                rebuildVisibleItems()
                notifyQueueChanged()
            }
            notifyLocaleChanged(settings.language)
        }
        notifySettingsChanged()
    }

    public func setOutputDirectory(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? CharlotteSettings.defaultOutputDirectory() : trimmed
        guard settings.outputDirectory != effective else { return }
        settings.outputDirectory = effective
        persistSettings()
        notifySettingsChanged()
    }

    public func setLanguage(_ locale: SupportedLocale) {
        guard settings.language != locale || localization.currentLocale != locale else { return }
        settings.language = locale
        persistSettings()
        syncAppleLanguages(for: locale)
        localization.setLocale(locale)
        if isFilterActive {
            rebuildVisibleItems()
            notifyQueueChanged()
        }
        notifySettingsChanged()
        notifyLocaleChanged(locale)
    }

    private func syncAppleLanguages(for locale: SupportedLocale) {
        userDefaults.set([Self.appleLanguageTag(for: locale)], forKey: "AppleLanguages")
    }

    public func setAppearance(_ newAppearance: AppAppearance) {
        appearance = newAppearance
        newAppearance.save(to: userDefaults)
        newAppearance.apply()
        notifySettingsChanged()
    }

    public func setWarnAboutMissingFonts(_ warn: Bool) {
        guard settings.warnAboutMissingFonts != warn else { return }
        settings.warnAboutMissingFonts = warn
        persistSettings()
        notifySettingsChanged()
    }

    public func resetAllSettingsToDefaults() {
        let previousLanguage = settings.language
        settings = CharlotteSettings()
        persistSettings()
        refreshGameDiscovery()
        if settings.language != previousLanguage {
            syncAppleLanguages(for: settings.language)
            localization.setLocale(settings.language)
            if isFilterActive {
                rebuildVisibleItems()
                notifyQueueChanged()
            }
            notifyLocaleChanged(settings.language)
        }
        notifySettingsChanged()
    }

    private func persistSettings() {
        do {
            try settingsStore.save(settings)
        } catch {
            appendLog(
                level: .error,
                message: localization.gui("SETTINGS_UNSAVED_LOG", values: ["error": error.localizedDescription])
            )
        }
    }

    // MARK: - Wine Game Discovery

    public func refreshGameDiscovery() {
        let config = WineGameDiscovery.Configuration(
            explicitGameDirectories: settings.manualGameDirectories.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
        )
        let discovery = WineGameDiscovery(configuration: config)
        discoveredGameInstalls = discovery.discoverInstalls()
        rebuildFontAndEngine(with: discovery)
        notifyGameDiscoveryChanged()
    }

    /// Validates one or more user-selected folders, persists newly added canonical Genshin Impact
    /// game roots into `settings.manualGameDirectories`, and refreshes discovery.
    ///
    /// - Returns: Newly persisted installations (`added`) and any selected folders containing no valid
    ///   `GenshinImpact_Data` or `YuanShen_Data` directory (`invalid`).
    @discardableResult
    public func addManualGameDirectories(
        _ urls: [URL]
    ) -> (added: [DiscoveredGameInstall], invalid: [URL]) {
        var existingCanonical = Set(
            settings.manualGameDirectories.map {
                CharlotteFileOps.canonicalURL(for: URL(fileURLWithPath: $0, isDirectory: true)).path
            }
        )
        var addedInstalls: [DiscoveredGameInstall] = []
        var invalidURLs: [URL] = []
        var newPaths: [String] = []

        for url in urls {
            let validated = WineGameDiscovery.validateGameDirectories(in: url, source: .explicitOverride)
            if validated.isEmpty {
                invalidURLs.append(url)
                continue
            }
            for install in validated {
                let canonicalPath = CharlotteFileOps.canonicalURL(for: install.gameDirectory).path
                if existingCanonical.insert(canonicalPath).inserted {
                    newPaths.append(canonicalPath)
                    addedInstalls.append(install)
                }
            }
        }

        if !newPaths.isEmpty {
            updateSettings { s in
                s.manualGameDirectories.append(contentsOf: newPaths)
            }
        }
        if !addedInstalls.isEmpty || (!urls.isEmpty && invalidURLs.count < urls.count) {
            refreshGameDiscovery()
        }
        return (added: addedInstalls, invalid: invalidURLs)
    }

    /// Removes a persisted manual game directory by canonical or exact path and refreshes discovery.
    public func removeManualGameDirectory(_ path: String) {
        let targetCanonical = CharlotteFileOps.canonicalURL(
            for: URL(fileURLWithPath: path, isDirectory: true)
        ).path
        let originalCount = settings.manualGameDirectories.count
        let filtered = settings.manualGameDirectories.filter { stored in
            if stored == path { return false }
            let storedCanonical = CharlotteFileOps.canonicalURL(
                for: URL(fileURLWithPath: stored, isDirectory: true)
            ).path
            return storedCanonical != targetCanonical
        }
        guard filtered.count != originalCount else { return }
        updateSettings { s in
            s.manualGameDirectories = filtered
        }
        refreshGameDiscovery()
    }

    /// Returns `true` iff `path` is persisted in `settings.manualGameDirectories`.
    public func isPersistedManualGameDirectory(_ path: String) -> Bool {
        let targetCanonical = CharlotteFileOps.canonicalURL(
            for: URL(fileURLWithPath: path, isDirectory: true)
        ).path
        return settings.manualGameDirectories.contains { stored in
            stored == path
                || CharlotteFileOps.canonicalURL(for: URL(fileURLWithPath: stored, isDirectory: true)).path == targetCanonical
        }
    }

    /// Compatibility wrapper forwarding to `addManualGameDirectories(_:)` (or clearing manual entries on `nil`).
    public func setExplicitGameDirectory(_ directory: URL?) {
        if let directory {
            _ = addManualGameDirectories([directory])
        } else {
            if !settings.manualGameDirectories.isEmpty {
                updateSettings { $0.manualGameDirectories.removeAll() }
            }
            refreshGameDiscovery()
        }
    }

    private func rebuildFontAndEngine(with discovery: WineGameDiscovery) {
        fontManager = FontManager(paths: paths, gameDiscovery: discovery)
        engine = CutsceneEngine(
            paths: paths,
            keysDatabase: keysDatabase,
            subtitleSyncManager: subtitleSyncManager,
            fontManager: fontManager,
            ffmpegRunner: ffmpegRunner,
            videoProcessor: gpuProcessor,
            recoveredKeysStore: recoveredKeysStore,
            localization: localization,
            autoSyncSubtitles: autoSyncSubtitles
        )
    }

    // MARK: - Queue Mutation & Discovery

    /// Adds `.usm` files (recursively expanding folders), deduplicating by canonical path, and triggers auto-probe.
    @discardableResult
    public func addURLs(_ urls: [URL], replaceExisting: Bool = false, autoProbe: Bool = true) -> [QueueItem] {
        guard canRunEngine else { return [] }

        var usmURLs: [URL] = []
        let fm = FileManager.default
        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let child as URL in enumerator {
                        if child.pathExtension.lowercased() == "usm" {
                            usmURLs.append(child.standardizedFileURL)
                        }
                    }
                } else {
                    appendLog(
                        level: .error,
                        message: localization.gui("FOLDER_UNREADABLE_LOG", values: [
                            "folder": url.path,
                            "error": localization.gui("MAC_STORE_DIR_ENUM_FAILED"),
                        ])
                    )
                }
            } else if url.pathExtension.lowercased() == "usm" {
                usmURLs.append(url)
            }
        }

        usmURLs.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        if replaceExisting {
            allItems.removeAll()
            selectedItemIDs.removeAll()
        }

        var existingPaths = Set(allItems.map { CharlotteFileOps.canonicalURL(for: $0.url).path })
        var existingFileNames = Set(allItems.map { $0.fileName.lowercased() })
        var added: [QueueItem] = []

        for fileURL in usmURLs {
            let canonical = CharlotteFileOps.canonicalURL(for: fileURL).path
            let lowerName = fileURL.lastPathComponent.lowercased()
            if !existingPaths.insert(canonical).inserted || !existingFileNames.insert(lowerName).inserted {
                appendLog(
                    level: .info,
                    message: localization.gui("ALREADY_QUEUED_LOG", values: ["file": fileURL.lastPathComponent])
                )
                continue
            }
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let stem = fileURL.deletingPathExtension().lastPathComponent
            let hasCard = cardsManifest?.requiresCardAssets(forStems: [stem]) ?? false
            let item = QueueItem(url: fileURL, sizeBytes: size, hasNameCard: hasCard, isChecked: false)
            allItems.append(item)
            added.append(item)
        }

        rebuildVisibleItems()
        notifyQueueChanged()
        notifySelectionChanged()

        if autoProbe && !added.isEmpty {
            probeItems(added)
        }
        return added
    }

    public func removeItems(withIDs ids: Set<UUID>) {
        guard canRunEngine, !ids.isEmpty else { return }
        allItems.removeAll { ids.contains($0.id) }
        selectedItemIDs.subtract(ids)
        rebuildVisibleItems()
        notifyQueueChanged()
        notifySelectionChanged()
    }

    // MARK: - Strictly Decoupled Selection (Inspector Focus) vs Checkmarks (Batch Scope)

    /// Updates Inspector selection (`NSTableView.selectedRowIndexes`) WITHOUT altering any `item.isChecked`.
    public func setSelectedItemIDs(_ ids: Set<UUID>) {
        guard selectedItemIDs != ids else { return }
        selectedItemIDs = ids
        notifySelectionChanged()
    }

    /// Toggles `isChecked` on a single row (Column 0 checkbox click), optionally applying a Shift+Click range
    /// in the current visual sort order — WITHOUT modifying `selectedItemIDs`!
    public func setChecked(_ checked: Bool, forItemID id: UUID, extendRange: Bool = false) {
        if extendRange,
           let anchorID = lastAnchorCheckedID,
           let anchorRow = visibleItems.firstIndex(where: { $0.id == anchorID }),
           let targetRow = visibleItems.firstIndex(where: { $0.id == id }) {
            let lower = min(anchorRow, targetRow)
            let upper = max(anchorRow, targetRow)
            let rangeIDs = Set(visibleItems[lower...upper].map(\.id))
            for i in allItems.indices where rangeIDs.contains(allItems[i].id) {
                allItems[i].isChecked = checked
            }
        } else {
            if let idx = allItems.firstIndex(where: { $0.id == id }) {
                allItems[idx].isChecked = checked
            }
        }
        lastAnchorCheckedID = id
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    /// Toggles `isChecked` for all given item IDs (e.g. pressing `Space` on focused rows).
    public func toggleChecked(forItemIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let anyUnchecked = allItems.contains { ids.contains($0.id) && !$0.isChecked }
        let targetState = anyUnchecked
        for i in allItems.indices where ids.contains(allItems[i].id) {
            allItems[i].isChecked = targetState
        }
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    /// Toggles Check All / Uncheck All over currently visible rows (Column 0 tri-state header checkbox).
    public func toggleAllVisibleChecked() {
        let visibleIDs = Set(visibleItems.map(\.id))
        guard !visibleIDs.isEmpty else { return }
        let allCurrentlyChecked = visibleItems.allSatisfy(\.isChecked)
        let target = !allCurrentlyChecked
        for i in allItems.indices where visibleIDs.contains(allItems[i].id) {
            allItems[i].isChecked = target
        }
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    public func uncheckAll() {
        var changed = false
        for i in allItems.indices where allItems[i].isChecked {
            allItems[i].isChecked = false
            changed = true
        }
        guard changed else { return }
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    public func checkAllVisible() {
        let visibleIDs = Set(visibleItems.map(\.id))
        var changed = false
        for i in allItems.indices where visibleIDs.contains(allItems[i].id) && !allItems[i].isChecked {
            allItems[i].isChecked = true
            changed = true
        }
        guard changed else { return }
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    // MARK: - Search Filter & Sorting

    public func setFilter(searchText: String? = nil, scope: QueueFilterScope? = nil) {
        if let searchText { filterSearchText = searchText }
        if let scope { filterScope = scope }
        rebuildVisibleItems()
        notifyQueueChanged()
        notifySelectionChanged()
    }

    public func clearFilter() {
        filterSearchText = ""
        filterScope = .all
        rebuildVisibleItems()
        notifyQueueChanged()
        notifySelectionChanged()
    }

    public func setSort(key: QueueSortKey, ascending: Bool) {
        sortKey = key
        sortAscending = ascending
        rebuildVisibleItems()
        notifyQueueChanged()
    }

    private func rebuildVisibleItems() {
        var filtered = allItems.filter {
            $0.matches(searchText: filterSearchText, scope: filterScope, localization: localization)
        }
        filtered.sort { lhs, rhs in
            let order: ComparisonResult
            switch sortKey {
            case .name:
                order = lhs.fileName.localizedStandardCompare(rhs.fileName)
            case .size:
                order = lhs.sizeBytes == rhs.sizeBytes ? .orderedSame : (lhs.sizeBytes < rhs.sizeBytes ? .orderedAscending : .orderedDescending)
            case .version:
                order = CharlotteFormatters.compareVersions(lhs.version, rhs.version)
            case .key:
                order = lhs.keyState == rhs.keyState ? .orderedSame : (lhs.keyState < rhs.keyState ? .orderedAscending : .orderedDescending)
            case .subtitles:
                order = lhs.subtitleSortKey == rhs.subtitleSortKey ? .orderedSame : (lhs.subtitleSortKey < rhs.subtitleSortKey ? .orderedAscending : .orderedDescending)
            case .status:
                order = lhs.statusSortOrder == rhs.statusSortOrder ? .orderedSame : (lhs.statusSortOrder < rhs.statusSortOrder ? .orderedAscending : .orderedDescending)
            case .progress:
                order = lhs.progress == rhs.progress ? .orderedSame : (lhs.progress < rhs.progress ? .orderedAscending : .orderedDescending)
            }
            if order == .orderedSame {
                return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
            }
            return sortAscending ? (order == .orderedAscending) : (order == .orderedDescending)
        }
        visibleItems = filtered
    }

    // MARK: - Probe, Convert, Crack, Overwrite Re-encode

    public func probeItems(_ items: [QueueItem]) {
        guard canRunEngine, !items.isEmpty else { return }
        activity = .probing
        isStopping = false
        notifyRunStateChanged()

        let urls = items.map(\.url)
        let idByName = Dictionary(items.map { ($0.fileName, $0.id) }, uniquingKeysWith: { first, _ in first })
        activeItemIDByFileName = idByName

        let currentEngine = engine
        activeEngine = currentEngine
        let keysDB = keysDatabase
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await currentEngine.probeAll(usmURLs: urls) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleEngineEvent(event)
                }
            }
            // Populate copyable key strings for probed items that have keys in local keys.json.
            let catalog = await keysDB.currentCatalog()
            var refreshedIDs = Set<UUID>()
            for i in self.allItems.indices where idByName[self.allItems[i].fileName] != nil {
                let item = self.allItems[i]
                if item.keyState == .present {
                    if item.streamCipher, let (_, group) = catalog.findEntry(forStem: item.stem),
                       let audio = group.audioKey, let aes = group.aesKey {
                        self.allItems[i].videoKey = "\(audio):\(aes)"
                        refreshedIDs.insert(item.id)
                    } else if let vk = catalog.findVideoKey(forStem: item.stem) {
                        self.allItems[i].videoKey = String(vk)
                        refreshedIDs.insert(item.id)
                    }
                }
            }
            if !refreshedIDs.isEmpty {
                self.rebuildVisibleItems()
                self.notifyProbeRowsChanged(refreshedIDs)
                self.notifySelectionChanged()
            }
            self.finishRun(notifyAttention: false)
        }
    }

    /// Starts conversion for `items` (defaulting to `primaryRunTargets`), honoring:
    /// - Immutable per-run `RunOptions` snapshot
    /// - 8-stem card asset pre-flight (`CardsManifest.requiresCardAssets(forStems:)`)
    /// - CoreText missing-font warning check (`SDK_JP_Web` / `SDK_SC_Web`)
    /// - Optional `manualKey` or `forceOverwrite` (sets `skipExisting = false` for `NotEncoded` re-encode!)
    public func startConversion(
        items explicitItems: [QueueItem]? = nil,
        manualKey: String? = nil,
        forceOverwrite: Bool = false
    ) {
        guard canRunEngine else { return }
        // Flush any open modeless Settings / Output edits BEFORE snapshotting options & output directory.
        onBeforeStartRun?()

        let targets = explicitItems ?? primaryRunTargets
        guard !targets.isEmpty else { return }

        let outputURL = resolvedOutputDirectoryURL
        var runOptionsSnapshot = settings.options
        if forceOverwrite {
            runOptionsSnapshot.skipExisting = false
        }

        isPreflighting = true
        notifyRunStateChanged()

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // 1. 8-stem card asset pre-flight check:
            // Only prompt for on-demand card assets if effectCards is ON AND at least one queued
            // cutscene stem actually matches the 8 supported card stems AND cards are not installed!
            if runOptionsSnapshot.effectCards,
               let manifest = self.cardsManifest,
               let manager = self.assetManager {
                let matchingStems = manifest.matchingCardStems(forStems: targets.map(\.stem))
                if !matchingStems.isEmpty {
                    let status = await manager.verifyInstalledCards()
                    let isReady: Bool
                    if case .installed = status { isReady = true } else { isReady = false }
                    if !isReady, let preflightHook = self.onCardAssetsRequired {
                        let decision = await preflightHook(matchingStems)
                        switch decision {
                        case .proceedWithCards:
                            break
                        case .proceedWithoutCards:
                            runOptionsSnapshot.effectCards = false
                        case .cancel:
                            self.cancelPreflight()
                            return
                        }
                    }
                }
            }

            // 2. CoreText missing-font warning check (`SDK_JP_Web` / `SDK_SC_Web`):
            if self.settings.warnAboutMissingFonts {
                let fontResult = self.fontManager.ensureFontsCached()
                if !fontResult.isComplete, let warnHook = self.onMissingFontsWarning {
                    let shouldContinue = await warnHook(fontResult.missing)
                    if !shouldContinue {
                        self.cancelPreflight()
                        return
                    }
                }
            }

            if Task.isCancelled {
                self.cancelPreflight()
                return
            }

            // 3. Prepare queue states & immutable run engine.
            self.isPreflighting = false
            self.beginJobRun(activity: .converting, targets: targets)

            let runEngine: CutsceneEngine
            if let manualKey {
                let overrideKeys = KeysDatabase(paths: self.paths, manualKey: manualKey)
                runEngine = CutsceneEngine(
                    paths: self.paths,
                    keysDatabase: overrideKeys,
                    subtitleSyncManager: self.subtitleSyncManager,
                    fontManager: self.fontManager,
                    ffmpegRunner: self.ffmpegRunner,
                    videoProcessor: self.gpuProcessor,
                    recoveredKeysStore: self.recoveredKeysStore,
                    localization: self.localization,
                    autoSyncSubtitles: self.autoSyncSubtitles
                )
            } else {
                runEngine = self.engine
            }
            self.activeEngine = runEngine

            do {
                _ = try await runEngine.processAll(
                    usmURLs: targets.map(\.url),
                    outputDirectory: outputURL,
                    options: runOptionsSnapshot
                ) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleEngineEvent(event)
                    }
                }
            } catch is CancellationError {
                // Cancellation already reflected by engine events.
            } catch {
                self.appendLog(level: .error, message: error.localizedDescription)
                self.activeRunHadFailure = true
            }

            self.finishRun(notifyAttention: true)
        }
    }

    /// Re-encodes one or more items (such as `NotEncoded` amber fallback outputs) with `skipExisting = false`.
    public func reencodeOverwrite(items: [QueueItem]) {
        startConversion(items: items, manualKey: nil, forceOverwrite: true)
    }

    /// Retries all currently failed (`.error`) items — matching upstream `MonsieurVerite` (`NotEncoded` excluded).
    public func retryFailed() {
        let failed = failedItems
        guard !failed.isEmpty else { return }
        startConversion(items: failed)
    }

    /// Starts offline pre-7.1 key recovery for `items`, filtering out 7.1+ stream-cipher files with a warning log.
    public func recoverKeys(for items: [QueueItem]) {
        guard canRunEngine, !items.isEmpty else { return }
        let crackable = items.filter { !$0.streamCipher }
        let skippedStreamCount = items.count - crackable.count
        if skippedStreamCount > 0 {
            appendLog(
                level: .warning,
                message: localization.gui("LEFT_OUT_STREAM_CIPHER_LOG", values: ["count": String(skippedStreamCount)])
            )
        }
        guard !crackable.isEmpty else { return }

        beginJobRun(activity: .cracking, targets: crackable)
        let currentEngine = engine
        activeEngine = currentEngine

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await currentEngine.crackAll(
                usmURLs: crackable.map(\.url),
                persistRecoveredKeys: true
            ) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleEngineEvent(event)
                }
            }
            self.finishRun(notifyAttention: true)
        }
    }

    /// Requests skipping the currently executing cutscene file.
    public func skipCurrentFile() {
        guard isRunningJobs, let fileName = currentJobFileName else { return }
        if let id = activeItemIDByFileName[fileName],
           let idx = allItems.firstIndex(where: { $0.id == id }) {
            allItems[idx].detail = localization.gui("SKIPPING_DETAIL")
            syncVisibleItem(atAllIndex: idx)
            notifyProgressTick(id: id, progress: allItems[idx].progress, status: allItems[idx].status, stage: allItems[idx].stage)
        }
        (activeEngine ?? engine).skip(fileName: fileName)
    }

    /// Requests cooperative cancellation first; if already stopping, escalates immediately to Force Stop.
    public func cancelOrForceStop() {
        guard isBusy else { return }
        if isPreflighting {
            activeTask?.cancel()
            cancelPreflight()
            return
        }
        if isStopping {
            forceStopNow()
            return
        }
        isStopping = true
        notifyRunStateChanged()
        (activeEngine ?? engine).cancel()
        activeTask?.cancel()
    }

    /// Immediately terminates active child `ffmpeg` processes and cancels the current task.
    public func forceStopNow() {
        isStopping = true
        notifyRunStateChanged()
        (activeEngine ?? engine).cancel()
        activeTask?.cancel()
        let runner = ffmpegRunner
        DispatchQueue.global(qos: .userInitiated).async {
            runner.terminateAllActiveProcesses(gracePeriod: 0.25)
        }
    }

    /// Deterministic bounded shutdown invoked by `AppDelegate.applicationShouldTerminate`.
    public func forceStopAndDrain(timeout: Duration = .milliseconds(1_500)) async {
        guard isBusy else {
            ffmpegRunner.terminateAllActiveProcesses(gracePeriod: 0.25)
            return
        }
        forceStopNow()
        let task = activeTask
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await task?.value
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
        ffmpegRunner.terminateAllActiveProcesses(gracePeriod: 0.2)
        dockProgress.clear()
    }

    // MARK: - Log Management

    public func appendLog(level: LogLevel, message: String) {
        let entry = logBuffer.append(level: level, message: message)
        if level == .warning || level == .error {
            unreadLogWarningOrError = true
        }
        for observer in logObservers.values {
            observer(entry)
        }
    }

    public func clearLog() {
        logBuffer.clear()
        unreadLogWarningOrError = false
        for observer in logClearObservers.values {
            observer()
        }
    }

    public func markLogRead() {
        if unreadLogWarningOrError {
            unreadLogWarningOrError = false
            notifyRunStateChanged()
        }
    }

    // MARK: - Engine Event Application (Public for Unit Testing)

    public func handleEngineEvent(_ event: EngineEvent) {
        switch event {
        case .sessionStart:
            break

        case .log(let level, let message):
            appendLog(level: level, message: message)

        case .probe(let probe):
            guard let id = activeItemIDByFileName[probe.file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            allItems[idx].isProbed = true
            allItems[idx].version = probe.version
            allItems[idx].streamCipher = probe.streamCipher
            if allItems[idx].keyState != .recovered {
                allItems[idx].keyState = probe.hasKey ? .present : .missing
            }
            allItems[idx].subtitles = probe.subtitles
            allItems[idx].hasNameCard = cardsManifest?.requiresCardAssets(forStems: [probe.stem]) ?? false
            rebuildVisibleItems()
            notifyProbeRowsChanged([id])
            if selectedItemIDs.contains(id) {
                notifySelectionChanged()
            }

        case .jobStart(let file, _):
            currentJobFileName = file
            guard let id = activeItemIDByFileName[file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            allItems[idx].status = .running
            allItems[idx].stage = nil
            allItems[idx].detail = nil
            allItems[idx].progress = 0.0
            allItems[idx].hasProgress = true
            if sortKey == .status || sortKey == .progress || filterScope != .all {
                rebuildVisibleItems()
                notifyQueueChanged()
            } else {
                syncVisibleItem(atAllIndex: idx)
                notifyProgressTick(id: id, progress: 0.0, status: .running, stage: nil)
            }
            notifyRunStateChanged()
            if selectedItemIDs.contains(id) {
                notifySelectionChanged()
            }

        case .stageStart(let stage, _, _):
            guard let file = currentJobFileName,
                  let id = activeItemIDByFileName[file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            allItems[idx].stage = stage
            allItems[idx].progress = 0.0
            syncVisibleItem(atAllIndex: idx)
            notifyProgressTick(id: id, progress: 0.0, status: allItems[idx].status, stage: stage)

        case .stageEnd:
            break

        case .progress(let stage, let current, let total):
            guard let file = currentJobFileName,
                  let id = activeItemIDByFileName[file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            let frac = total > 0 ? min(max(Double(current) / Double(total), 0.0), 1.0) : 0.0
            allItems[idx].stage = stage
            allItems[idx].progress = frac
            allItems[idx].hasProgress = true
            syncVisibleItem(atAllIndex: idx)
            notifyProgressTick(id: id, progress: frac, status: allItems[idx].status, stage: stage)
            updateDockProgressIfRunning()

        case .jobSkipped(let file, let reason):
            guard let id = activeItemIDByFileName[file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            allItems[idx].status = .skipped
            allItems[idx].stage = nil
            allItems[idx].hasProgress = false
            switch reason {
            case .exists:
                allItems[idx].detail = localization.gui("SKIP_EXISTS_DETAIL")
            case .noKey:
                allItems[idx].detail = localization.gui("KEY_MISSING_TIP")
            case .requested:
                allItems[idx].detail = localization.gui("SKIP_REQUESTED_DETAIL")
            }
            activeRunCompletedJobs += 1
            rebuildVisibleItems()
            notifyQueueChanged()
            updateDockProgressIfRunning()
            if selectedItemIDs.contains(id) {
                notifySelectionChanged()
            }

        case .result(let file, _, let outputPath, let status):
            guard let id = activeItemIDByFileName[file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            let jobStatus = status.jobStatus // `.ok -> .done`, `.encodeFailed -> .notEncoded`
            allItems[idx].status = jobStatus
            allItems[idx].stage = nil
            allItems[idx].progress = 1.0
            allItems[idx].hasProgress = true
            allItems[idx].outputPath = outputPath
            if jobStatus == .notEncoded {
                allItems[idx].detail = localization.gui("NOT_ENCODED_DETAIL")
            } else {
                allItems[idx].detail = nil
            }
            activeRunCompletedJobs += 1
            rebuildVisibleItems()
            notifyQueueChanged()
            updateDockProgressIfRunning()
            if selectedItemIDs.contains(id) {
                notifySelectionChanged()
            }

        case .error(let file, let message):
            activeRunHadFailure = true
            if !file.isEmpty,
               let id = activeItemIDByFileName[file],
               let idx = allItems.firstIndex(where: { $0.id == id }) {
                allItems[idx].status = .error
                allItems[idx].stage = nil
                allItems[idx].detail = message
                allItems[idx].hasProgress = true
                activeRunCompletedJobs += 1
                rebuildVisibleItems()
                notifyQueueChanged()
                if selectedItemIDs.contains(id) {
                    notifySelectionChanged()
                }
            }
            updateDockProgressIfRunning()

        case .cancelled(let file):
            for i in allItems.indices where activeRunIDs.contains(allItems[i].id) {
                if allItems[i].status == .queued || allItems[i].status == .running || allItems[i].fileName == file {
                    allItems[i].status = .cancelled
                    allItems[i].stage = nil
                    allItems[i].hasProgress = false
                }
            }
            rebuildVisibleItems()
            notifyQueueChanged()

        case .crack(let crack):
            guard let id = activeItemIDByFileName[crack.file],
                  let idx = allItems.firstIndex(where: { $0.id == id }) else { return }
            if let vk = crack.videoKey {
                allItems[idx].keyState = .recovered
                allItems[idx].videoKey = String(vk)
                if activity == .cracking {
                    allItems[idx].status = .done
                    allItems[idx].progress = 1.0
                    allItems[idx].hasProgress = true
                    allItems[idx].detail = nil
                    activeRunCompletedJobs += 1
                }
            } else if activity == .cracking {
                let reason = crack.reason ?? localization.gui("MAC_STORE_UNRECOVERABLE")
                allItems[idx].status = .error
                allItems[idx].detail = reason
                allItems[idx].hasProgress = true
                activeRunHadFailure = true
                activeRunCompletedJobs += 1
                appendLog(
                    level: .warning,
                    message: localization.gui("KEY_NOT_RECOVERABLE_LOG", values: [
                        "file": crack.file,
                        "reason": reason,
                    ])
                )
            }
            rebuildVisibleItems()
            notifyQueueChanged()
            updateDockProgressIfRunning()
            if selectedItemIDs.contains(id) {
                notifySelectionChanged()
            }

        case .crackSummary(let summary):
            appendLog(
                level: .info,
                message: localization.gui("CRACK_SUMMARY_LOG", values: [
                    "recovered": String(summary.recovered),
                    "unrecovered": String(summary.unrecovered),
                ])
            )
        }
    }

    // MARK: - Private Run Lifecycle Helpers

    internal func beginJobRun(activity: EngineActivity, targets: [QueueItem]) {
        self.activity = activity
        self.isPreflighting = false
        self.isStopping = false
        self.currentJobFileName = nil
        self.activeRunHadFailure = false
        self.activeRunTotalJobs = targets.count
        self.activeRunCompletedJobs = 0
        self.activeRunIDs = targets.map(\.id)
        self.activeItemIDByFileName = Dictionary(targets.map { ($0.fileName, $0.id) }, uniquingKeysWith: { first, _ in first })

        let targetIDSet = Set(activeRunIDs)
        for i in allItems.indices where targetIDSet.contains(allItems[i].id) {
            allItems[i].status = .queued
            allItems[i].stage = nil
            allItems[i].detail = nil
            allItems[i].progress = 0.0
            allItems[i].hasProgress = false
        }

        rebuildVisibleItems()
        notifyQueueChanged()
        notifyRunStateChanged()
        dockProgress.update(progress: 0.0, state: .normal, activeCount: targets.count)
    }

    private func cancelPreflight() {
        isPreflighting = false
        activeTask = nil
        activeEngine = nil
        notifyRunStateChanged()
    }

    private func syncVisibleItem(atAllIndex allIdx: Int) {
        let updated = allItems[allIdx]
        if let visIdx = visibleItems.firstIndex(where: { $0.id == updated.id }) {
            visibleItems[visIdx] = updated
        }
    }

    private func finishRun(notifyAttention: Bool) {
        let wasJobRun = isRunningJobs
        activity = .idle
        isPreflighting = false
        isStopping = false
        currentJobFileName = nil
        activeTask = nil
        activeEngine = nil
        activeRunIDs.removeAll()
        activeItemIDByFileName.removeAll()
        dockProgress.clear()
        notifyRunStateChanged()
        notifyQueueChanged()
        notifySelectionChanged()

        if notifyAttention && wasJobRun, let app = NSApp, !app.isActive {
            app.requestUserAttention(.informationalRequest)
        }
    }

    private func updateDockProgressIfRunning() {
        guard isRunningJobs else { return }
        let state: DockProgressState = activeRunHadFailure ? .error : .normal
        dockProgress.update(
            progress: activeRunAggregateProgress,
            state: state,
            activeCount: max(1, activeRunTotalJobs - activeRunCompletedJobs)
        )
    }

    // MARK: - Private Notification Dispatchers

    private func notifyQueueChanged() {
        for observer in queueObservers.values { observer() }
    }

    private func notifySelectionChanged() {
        for observer in selectionObservers.values { observer() }
    }

    private func notifyProgressTick(id: UUID, progress: Double, status: JobStatus, stage: String?) {
        for observer in progressObservers.values {
            observer(id, progress, status, stage)
        }
    }

    private func notifyProbeRowsChanged(_ ids: Set<UUID>) {
        for observer in probeRowObservers.values {
            observer(ids)
        }
    }

    private func notifyRunStateChanged() {
        for observer in runStateObservers.values { observer() }
    }

    private func notifySettingsChanged() {
        for observer in settingsObservers.values { observer() }
    }

    private func notifyLocaleChanged(_ locale: SupportedLocale) {
        for observer in localeObservers.values { observer(locale) }
    }

    private func notifyGameDiscoveryChanged() {
        for observer in gameDiscoveryObservers.values { observer() }
    }
}
