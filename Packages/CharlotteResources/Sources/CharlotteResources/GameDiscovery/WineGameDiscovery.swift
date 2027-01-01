import Foundation

/// Genshin Impact server region.
public enum GameRegion: String, Sendable, CaseIterable, Codable, Hashable {
    case global
    case cn

    /// Required Unity data directory name anchoring discovery strictly to Genshin Impact.
    public var dataDirectoryName: String {
        switch self {
        case .global: "GenshinImpact_Data"
        case .cn: "YuanShen_Data"
        }
    }

    /// Windows executable name inside the Wine install directory.
    public var executableName: String {
        switch self {
        case .global: "GenshinImpact.exe"
        case .cn: "YuanShen.exe"
        }
    }
}

/// Discovery tier that located a Genshin Impact installation.
public enum GameDiscoverySource: String, Sendable, CaseIterable, Codable, Hashable {
    case explicitOverride
    case runningProcess
    case hoYoLauncher
    case crossOver
    case yaagl
    case genericWine

    /// `true` when this installation was explicitly supplied by the user (manual folder or `CHARLOTTE_GAME_DIR`).
    public var isManual: Bool {
        self == .explicitOverride
    }

    /// `true` when this installation was discovered automatically from macOS Wine or launcher tiers.
    public var isAutoDetected: Bool {
        !isManual
    }
}

/// A validated macOS Wine Genshin Impact installation strictly anchored to
/// `GenshinImpact_Data` (Global) or `YuanShen_Data` (CN).
public struct DiscoveredGameInstall: Sendable, Equatable, Hashable, Codable {
    public let region: GameRegion
    public let source: GameDiscoverySource
    public let gameDirectory: URL
    public let dataDirectory: URL
    public let videoDirectory: URL?
    public let fontDirectory: URL?
    public let winePrefix: URL?

    /// `true` when this installation came from manual configuration (`.explicitOverride`).
    public var isManual: Bool {
        source.isManual
    }

    /// `true` when this installation came from auto-detection tiers (Tiers 2–6).
    public var isAutoDetected: Bool {
        source.isAutoDetected
    }

    public init(
        region: GameRegion,
        source: GameDiscoverySource,
        gameDirectory: URL,
        dataDirectory: URL,
        videoDirectory: URL?,
        fontDirectory: URL?,
        winePrefix: URL?
    ) {
        self.region = region
        self.source = source
        self.gameDirectory = gameDirectory
        self.dataDirectory = dataDirectory
        self.videoDirectory = videoDirectory
        self.fontDirectory = fontDirectory
        self.winePrefix = winePrefix
    }
}

/// 6-tier macOS Wine Genshin Impact game discovery engine supporting both Global
/// (`GenshinImpact_Data`) and CN (`YuanShen_Data`) installations.
public struct WineGameDiscovery: Sendable {
    /// Injectable environment & search paths for deterministic unit testing.
    public struct Configuration: Sendable {
        /// Explicitly configured user game directories scanned in Tier 1 (may contain multiple CN/Global installs).
        public var explicitGameDirectories: [URL]

        /// Backward-compatible single-directory accessor mapped to the first entry of `explicitGameDirectories`.
        public var explicitGameDirectory: URL? {
            get { explicitGameDirectories.first }
            set {
                if let newValue {
                    explicitGameDirectories = [newValue]
                } else {
                    explicitGameDirectories = []
                }
            }
        }

        public let environment: [String: String]
        public let homeDirectory: URL
        public let applicationSupportDirectory: URL
        public let runningProcessesProvider: @Sendable () -> [InspectedProcess]

        public init(
            explicitGameDirectories: [URL] = [],
            explicitGameDirectory: URL? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
            applicationSupportDirectory: URL? = nil,
            runningProcessesProvider: @escaping @Sendable () -> [InspectedProcess] = {
                ProcessInspector.snapshotRunningProcesses()
            }
        ) {
            var combined: [URL] = []
            if let explicitGameDirectory {
                combined.append(explicitGameDirectory)
            }
            combined.append(contentsOf: explicitGameDirectories)
            self.explicitGameDirectories = combined
            self.environment = environment
            self.homeDirectory = homeDirectory
            self.applicationSupportDirectory = applicationSupportDirectory
                ?? homeDirectory
                    .appendingPathComponent("Library", isDirectory: true)
                    .appendingPathComponent("Application Support", isDirectory: true)
            self.runningProcessesProvider = runningProcessesProvider
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Runs the full 6-tier discovery chain and returns deduplicated, strictly anchored
    /// Genshin Impact installations in priority order.
    public func discoverInstalls() -> [DiscoveredGameInstall] {
        var found: [DiscoveredGameInstall] = []
        var seenCanonicalPaths: [String: Int] = [:]

        func register(_ candidate: DiscoveredGameInstall) {
            let key = CharlotteFileOps.canonicalURL(for: candidate.gameDirectory).path
            if let existingIndex = seenCanonicalPaths[key] {
                // Keep higher-priority tier, but fill in winePrefix if newly discovered.
                let existing = found[existingIndex]
                if existing.winePrefix == nil, let prefix = candidate.winePrefix {
                    found[existingIndex] = DiscoveredGameInstall(
                        region: existing.region,
                        source: existing.source,
                        gameDirectory: existing.gameDirectory,
                        dataDirectory: existing.dataDirectory,
                        videoDirectory: existing.videoDirectory,
                        fontDirectory: existing.fontDirectory,
                        winePrefix: prefix
                    )
                }
                return
            }
            seenCanonicalPaths[key] = found.count
            found.append(candidate)
        }

        // Tier 1: Explicit user override / CHARLOTTE_GAME_DIR
        for install in discoverTier1ExplicitOverride() {
            register(install)
        }

        // Tier 2: Running Wine processes via Darwin libproc + sysctl(KERN_PROCARGS2)
        for install in discoverTier2RunningProcesses() {
            register(install)
        }

        // Tier 3: Read-only HoYoLauncher state.sqlite
        for install in discoverTier3HoYoLauncher() {
            register(install)
        }

        // Tier 4: CrossOver / CrossOver Preview bottles user.reg + dosdevices/<drive>:
        for install in discoverTier4CrossOver() {
            register(install)
        }

        // Tier 5: Yaagl* & HoYoPlay .storage/*.neustorage
        for install in discoverTier5Yaagl() {
            register(install)
        }

        // Tier 6: Generic Wine (~/.wine, Whisky, ~/Games/Genshin Impact/{CN_Game,OS_Game})
        for install in discoverTier6GenericWine() {
            register(install)
        }

        return found
    }

    /// Validates a single directory as a Genshin Impact install, strictly requiring either
    /// `GenshinImpact_Data` or `YuanShen_Data`.
    ///
    /// Accepts `<gameDir>`, `<gameDir>/{GenshinImpact_Data,YuanShen_Data}`, or a descendant inside
    /// those data directories. For `.explicitOverride` user selections, also resolves a parent Wine
    /// prefix/bottle folder (via `user.reg` or standard `drive_c` paths) or an immediate parent folder
    /// containing valid Genshin Impact installation subdirectories.
    public static func validateGameDirectory(
        _ directory: URL,
        preferredRegion: GameRegion? = nil,
        source: GameDiscoverySource = .explicitOverride,
        winePrefix: URL? = nil
    ) -> DiscoveredGameInstall? {
        if let direct = validateDirectGameDirectory(
            directory,
            preferredRegion: preferredRegion,
            source: source,
            winePrefix: winePrefix
        ) {
            return direct
        }
        guard source == .explicitOverride else {
            return nil
        }
        return validateGameDirectories(
            in: directory,
            preferredRegion: preferredRegion,
            source: source,
            winePrefix: winePrefix
        ).first
    }

    /// Validates a user-chosen folder and returns ALL deduplicated Genshin Impact installations anchored
    /// strictly to `GenshinImpact_Data` or `YuanShen_Data` (supporting direct game roots, data folders,
    /// Wine bottles/prefixes, or parent folders containing both CN and Global installs).
    public static func validateGameDirectories(
        in directory: URL,
        preferredRegion: GameRegion? = nil,
        source: GameDiscoverySource = .explicitOverride,
        winePrefix: URL? = nil
    ) -> [DiscoveredGameInstall] {
        if let direct = validateDirectGameDirectory(
            directory,
            preferredRegion: preferredRegion,
            source: source,
            winePrefix: winePrefix
        ) {
            return [direct]
        }

        let fm = FileManager.default
        let canonical = CharlotteFileOps.canonicalURL(for: directory)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonical.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        var results: [DiscoveredGameInstall] = []
        var seenPaths = Set<String>()
        func appendUnique(_ install: DiscoveredGameInstall) {
            let key = CharlotteFileOps.canonicalURL(for: install.gameDirectory).path
            if seenPaths.insert(key).inserted {
                results.append(install)
            }
        }

        // 1. Wine prefix / bottle (`user.reg` + `dosdevices/<drive>:`)
        for install in discoverFromWinePrefixStatic(canonical, source: source) {
            appendUnique(install)
        }

        // 2. Standard Wine `drive_c` Genshin Impact directories inside a prefix folder
        let driveC = canonical.appendingPathComponent("drive_c", isDirectory: true)
        var driveCIsDir: ObjCBool = false
        if fm.fileExists(atPath: driveC.path, isDirectory: &driveCIsDir), driveCIsDir.boolValue {
            let resolvedPrefix = winePrefix ?? canonical
            let driveCCandidates = [
                "Program Files/Genshin Impact/Genshin Impact game",
                "Program Files/Genshin Impact/Genshin Impact Game",
                "Program Files/Genshin Impact",
                "Program Files/YuanShen/Genshin Impact Game",
                "Program Files (x86)/Genshin Impact/Genshin Impact game",
                "Program Files (x86)/Genshin Impact/Genshin Impact Game",
            ]
            for rel in driveCCandidates {
                let candidate = driveC.appendingPathComponent(rel, isDirectory: true)
                if let validated = validateDirectGameDirectory(
                    candidate,
                    preferredRegion: preferredRegion,
                    source: source,
                    winePrefix: resolvedPrefix
                ) {
                    appendUnique(validated)
                }
            }
        }

        // 3. Immediate child directories (e.g., parent folder containing `CN_Game` and `OS_Game`)
        if let children = try? fm.contentsOfDirectory(
            at: canonical,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &childIsDir), childIsDir.boolValue else {
                    continue
                }
                if let validated = validateDirectGameDirectory(
                    child,
                    preferredRegion: preferredRegion,
                    source: source,
                    winePrefix: winePrefix
                ) {
                    appendUnique(validated)
                }
            }
        }

        return results
    }

    private static func validateDirectGameDirectory(
        _ directory: URL,
        preferredRegion: GameRegion? = nil,
        source: GameDiscoverySource,
        winePrefix: URL? = nil
    ) -> DiscoveredGameInstall? {
        let fm = FileManager.default
        let canonical = CharlotteFileOps.canonicalURL(for: directory)

        // Allow callers to pass `<gameDir>`, `<gameDir>/{GenshinImpact_Data,YuanShen_Data}`,
        // or a subdirectory nested inside `{GenshinImpact_Data,YuanShen_Data}`.
        var baseDir = canonical
        var forcedRegion = preferredRegion
        let components = canonical.pathComponents
        if let dataIdx = components.lastIndex(where: {
            $0 == GameRegion.global.dataDirectoryName || $0 == GameRegion.cn.dataDirectoryName
        }), dataIdx > 0 {
            let matchedName = components[dataIdx]
            let parentComponents = Array(components[0..<dataIdx])
            let parentPath = NSString.path(withComponents: parentComponents)
            baseDir = CharlotteFileOps.canonicalURL(for: URL(fileURLWithPath: parentPath, isDirectory: true))
            forcedRegion = (matchedName == GameRegion.global.dataDirectoryName) ? .global : .cn
        }

        let regionsToCheck: [GameRegion]
        if let forcedRegion {
            regionsToCheck = [forcedRegion] + GameRegion.allCases.filter { $0 != forcedRegion }
        } else {
            regionsToCheck = [.global, .cn]
        }

        for region in regionsToCheck {
            let dataDir = baseDir.appendingPathComponent(region.dataDirectoryName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dataDir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            let videoCandidate = dataDir
                .appendingPathComponent("StreamingAssets", isDirectory: true)
                .appendingPathComponent("VideoAssets", isDirectory: true)
                .appendingPathComponent("StandaloneWindows64", isDirectory: true)
            var videoIsDir: ObjCBool = false
            let videoDir = (fm.fileExists(atPath: videoCandidate.path, isDirectory: &videoIsDir) && videoIsDir.boolValue)
                ? CharlotteFileOps.canonicalURL(for: videoCandidate)
                : nil

            let fontCandidate = dataDir
                .appendingPathComponent("StreamingAssets", isDirectory: true)
                .appendingPathComponent("MiHoYoSDKRes", isDirectory: true)
                .appendingPathComponent("HttpServerResources", isDirectory: true)
                .appendingPathComponent("font", isDirectory: true)
            var fontIsDir: ObjCBool = false
            let fontDir = (fm.fileExists(atPath: fontCandidate.path, isDirectory: &fontIsDir) && fontIsDir.boolValue)
                ? CharlotteFileOps.canonicalURL(for: fontCandidate)
                : nil

            return DiscoveredGameInstall(
                region: region,
                source: source,
                gameDirectory: CharlotteFileOps.canonicalURL(for: baseDir),
                dataDirectory: CharlotteFileOps.canonicalURL(for: dataDir),
                videoDirectory: videoDir,
                fontDirectory: fontDir,
                winePrefix: winePrefix.map { CharlotteFileOps.canonicalURL(for: $0) }
            )
        }

        return nil
    }

    // MARK: - Tier Implementations

    private func discoverTier1ExplicitOverride() -> [DiscoveredGameInstall] {
        var candidates: [URL] = configuration.explicitGameDirectories
        if let envPath = configuration.environment["CHARLOTTE_GAME_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty
        {
            let expanded = (envPath as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
        }
        return candidates.flatMap {
            Self.validateGameDirectories(in: $0, source: .explicitOverride)
        }
    }

    private func discoverTier2RunningProcesses() -> [DiscoveredGameInstall] {
        let matched = ProcessInspector.matchGenshinProcesses(in: configuration.runningProcessesProvider())
        var installs: [DiscoveredGameInstall] = []

        for proc in matched {
            let prefixURL = proc.winePrefix.map {
                URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
            }

            // 1. Resolve the matched executable argument directly (POSIX or Windows via WINEPREFIX).
            let resolvedExeURL: URL?
            if proc.matchedExecutableArgument.hasPrefix("/") {
                resolvedExeURL = URL(fileURLWithPath: proc.matchedExecutableArgument)
            } else if let prefixURL {
                resolvedExeURL = WineRegistryParser.resolveWindowsPath(
                    proc.matchedExecutableArgument,
                    inWinePrefix: prefixURL
                )
            } else {
                resolvedExeURL = nil
            }

            if let exeURL = resolvedExeURL {
                let gameDir = exeURL.deletingLastPathComponent()
                if let validated = Self.validateGameDirectory(
                    gameDir,
                    preferredRegion: proc.region,
                    source: .runningProcess,
                    winePrefix: prefixURL
                ) {
                    installs.append(validated)
                    continue
                }
            }

            // 2. If exe argument was relative (e.g. "YuanShen.exe"), inspect WINEPREFIX/user.reg.
            if let prefixURL {
                installs.append(contentsOf: discoverFromWinePrefix(prefixURL, source: .runningProcess))
            }
        }

        return installs
    }

    private func discoverTier3HoYoLauncher() -> [DiscoveredGameInstall] {
        let hoYoDir = configuration.applicationSupportDirectory
            .appendingPathComponent("HoYoLauncher", isDirectory: true)
        let dbURL = hoYoDir.appendingPathComponent("state.sqlite", isDirectory: false)
        let rows = HoYoLauncherSQLiteReader.readGenshinEntries(from: dbURL)

        let fm = FileManager.default
        let crossOverBottles = configuration.applicationSupportDirectory
            .appendingPathComponent("CrossOver", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)

        var installs: [DiscoveredGameInstall] = []
        for row in rows {
            let gameURL = URL(fileURLWithPath: row.gameDirectoryPath, isDirectory: true)
            var prefixURL: URL?
            if let bottle = row.crossOverBottleName, !bottle.isEmpty {
                let candidate = crossOverBottles.appendingPathComponent(bottle, isDirectory: true)
                if fm.fileExists(atPath: candidate.path) {
                    prefixURL = candidate
                }
            }
            if prefixURL == nil {
                let managedPrefix = hoYoDir
                    .appendingPathComponent("prefixes", isDirectory: true)
                    .appendingPathComponent(row.instanceID, isDirectory: true)
                if fm.fileExists(atPath: managedPrefix.path) {
                    prefixURL = managedPrefix
                }
            }

            if let validated = Self.validateGameDirectory(
                gameURL,
                preferredRegion: row.region,
                source: .hoYoLauncher,
                winePrefix: prefixURL
            ) {
                installs.append(validated)
            }
        }
        return installs
    }

    private func discoverTier4CrossOver() -> [DiscoveredGameInstall] {
        let bottlesRoot = configuration.applicationSupportDirectory
            .appendingPathComponent("CrossOver", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)
        return discoverFromBottleContainer(bottlesRoot, source: .crossOver)
    }

    private func discoverTier5Yaagl() -> [DiscoveredGameInstall] {
        let fm = FileManager.default
        let appSupport = configuration.applicationSupportDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: appSupport,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var installs: [DiscoveredGameInstall] = []
        let sortedEntries = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }

        for entry in sortedEntries {
            let name = entry.lastPathComponent
            let storageDir = entry.appendingPathComponent(".storage", isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: storageDir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            if name.hasPrefix("Yaagl") {
                let file = storageDir.appendingPathComponent("game_install_dir.neustorage", isDirectory: false)
                if let path = readNeustoragePath(from: file),
                   let validated = Self.validateGameDirectory(
                       URL(fileURLWithPath: path, isDirectory: true),
                       source: .yaagl
                   )
                {
                    installs.append(validated)
                }
            }

            if name == "HoYoPlay" || name.hasPrefix("Yaagl") {
                let aggregatorFiles: [(String, GameRegion)] = [
                    ("yg_hk4e_os_game_install_dir.neustorage", .global),
                    ("yg_hk4e_cn_game_install_dir.neustorage", .cn),
                ]
                for (filename, region) in aggregatorFiles {
                    let file = storageDir.appendingPathComponent(filename, isDirectory: false)
                    if let path = readNeustoragePath(from: file),
                       let validated = Self.validateGameDirectory(
                           URL(fileURLWithPath: path, isDirectory: true),
                           preferredRegion: region,
                           source: .yaagl
                       )
                    {
                        installs.append(validated)
                    }
                }
            }
        }

        return installs
    }

    private func discoverTier6GenericWine() -> [DiscoveredGameInstall] {
        var installs: [DiscoveredGameInstall] = []

        // 1. Default ~/.wine prefix
        let dotWine = configuration.homeDirectory.appendingPathComponent(".wine", isDirectory: true)
        installs.append(contentsOf: discoverFromWinePrefix(dotWine, source: .genericWine))

        // 2. Whisky bottles
        let whiskyBottles = configuration.homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Containers", isDirectory: true)
            .appendingPathComponent("com.isaacmarovitz.Whisky", isDirectory: true)
            .appendingPathComponent("Bottles", isDirectory: true)
        installs.append(contentsOf: discoverFromBottleContainer(whiskyBottles, source: .genericWine))

        // 3. Well-known ~/Games/Genshin Impact/{OS_Game,CN_Game,Genshin Impact game}
        let gamesRoot = configuration.homeDirectory
            .appendingPathComponent("Games", isDirectory: true)
            .appendingPathComponent("Genshin Impact", isDirectory: true)
        let wellKnown: [(String, GameRegion?)] = [
            ("OS_Game", .global),
            ("CN_Game", .cn),
            ("Genshin Impact game", .global),
        ]
        for (folderName, region) in wellKnown {
            let candidate = gamesRoot.appendingPathComponent(folderName, isDirectory: true)
            if let validated = Self.validateGameDirectory(
                candidate,
                preferredRegion: region,
                source: .genericWine
            ) {
                installs.append(validated)
            }
        }

        return installs
    }

    private func discoverFromBottleContainer(
        _ bottlesRoot: URL,
        source: GameDiscoverySource
    ) -> [DiscoveredGameInstall] {
        let fm = FileManager.default
        guard let bottles = try? fm.contentsOfDirectory(
            at: bottlesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var installs: [DiscoveredGameInstall] = []
        for bottle in bottles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            installs.append(contentsOf: discoverFromWinePrefix(bottle, source: source))
        }
        return installs
    }

    private func discoverFromWinePrefix(
        _ prefixURL: URL,
        source: GameDiscoverySource
    ) -> [DiscoveredGameInstall] {
        Self.discoverFromWinePrefixStatic(prefixURL, source: source)
    }

    private static func discoverFromWinePrefixStatic(
        _ prefixURL: URL,
        source: GameDiscoverySource
    ) -> [DiscoveredGameInstall] {
        let userRegURL = prefixURL.appendingPathComponent("user.reg", isDirectory: false)
        guard FileManager.default.fileExists(atPath: userRegURL.path) else {
            return []
        }
        let matches = WineRegistryParser.parseGenshinInstallPaths(fromFileAt: userRegURL)
        var installs: [DiscoveredGameInstall] = []
        for match in matches {
            guard let resolvedURL = WineRegistryParser.resolveWindowsPath(
                match.windowsPath,
                inWinePrefix: prefixURL
            ) else {
                continue
            }
            if let validated = validateDirectGameDirectory(
                resolvedURL,
                preferredRegion: match.region,
                source: source,
                winePrefix: prefixURL
            ) {
                installs.append(validated)
            }
        }
        return installs
    }

    private func readNeustoragePath(from fileURL: URL) -> String? {
        guard let rawData = try? Data(contentsOf: fileURL),
              let rawText = String(data: rawData, encoding: .utf8)
        else {
            return nil
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // NeutralinoJS .neustorage files may contain either a raw POSIX path or a JSON string literal.
        if trimmed.hasPrefix("\""),
           let decoded = try? JSONDecoder().decode(String.self, from: Data(trimmed.utf8))
        {
            let cleaned = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : (cleaned as NSString).expandingTildeInPath
        }
        return (trimmed as NSString).expandingTildeInPath
    }
}
