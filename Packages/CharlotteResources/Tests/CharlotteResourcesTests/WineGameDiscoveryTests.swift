import Foundation
import SQLite3
import Testing
@testable import CharlotteResources

@Suite("WineGameDiscovery")
struct WineGameDiscoveryTests {
    @Test func `Resolves custom dosdevices drive symlinks and UTF-16 user.reg escapes`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "WineRegistry")
        defer { TestFixtures.removeTempDirectory(root) }

        let gamesMount = root.appendingPathComponent("GamesMount", isDirectory: true)
        let cnGame = gamesMount
            .appendingPathComponent("Genshin Impact", isDirectory: true)
            .appendingPathComponent("CN_Game", isDirectory: true)
        let unicodeGame = gamesMount
            .appendingPathComponent("原神", isDirectory: true)
            .appendingPathComponent("OS_Game", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cnGame.appendingPathComponent("YuanShen_Data", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: unicodeGame.appendingPathComponent("GenshinImpact_Data", isDirectory: true),
            withIntermediateDirectories: true
        )

        let bottle = root.appendingPathComponent("CrossOver/Bottles/TestBottle", isDirectory: true)
        let dosdevices = bottle.appendingPathComponent("dosdevices", isDirectory: true)
        let driveC = bottle.appendingPathComponent("drive_c", isDirectory: true)
        try FileManager.default.createDirectory(at: dosdevices, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: driveC, withIntermediateDirectories: true)

        try FileManager.default.createSymbolicLink(
            atPath: dosdevices.appendingPathComponent("c:").path,
            withDestinationPath: "../drive_c"
        )
        try FileManager.default.createSymbolicLink(
            atPath: dosdevices.appendingPathComponent("g:").path,
            withDestinationPath: gamesMount.path
        )
        // Double-colon raw device link must NEVER be treated as a drive root.
        try FileManager.default.createSymbolicLink(
            atPath: dosdevices.appendingPathComponent("d::").path,
            withDestinationPath: "/dev/null"
        )

        let userReg = #"""
            WINE REGISTRY Version 2
            ;; All keys relative to \\User\\S-1-5-21

            [Software\\miHoYo\\HYP\\1_1\\hk4e_cn] 1735600000
            #time=1db5b1111111111
            "GameInstallPath"="G:\\Genshin Impact\\CN_Game"

            [Software\\Cognosphere\\HYP\\1_0\\hk4e_global] 1735600000
            "GameInstallPath"="G:\\\x539f\x795e\\OS_Game"
            """#

        let matches = WineRegistryParser.parseGenshinInstallPaths(from: userReg)
        #expect(matches.count == 2)
        #expect(matches[0].region == .cn)
        #expect(matches[0].windowsPath == #"G:\Genshin Impact\CN_Game"#)
        #expect(matches[1].region == .global)
        #expect(matches[1].windowsPath == #"G:\原神\OS_Game"#)

        let resolvedCN = try #require(
            WineRegistryParser.resolveWindowsPath(matches[0].windowsPath, inWinePrefix: bottle)
        )
        let resolvedGlobal = try #require(
            WineRegistryParser.resolveWindowsPath(matches[1].windowsPath, inWinePrefix: bottle)
        )
        #expect(CharlotteFileOps.canonicalURL(for: resolvedCN) == CharlotteFileOps.canonicalURL(for: cnGame))
        #expect(CharlotteFileOps.canonicalURL(for: resolvedGlobal) == CharlotteFileOps.canonicalURL(for: unicodeGame))

        // Unmapped drive D: (where only d:: raw device exists) returns nil.
        #expect(WineRegistryParser.resolveWindowsPath(#"D:\Genshin"#, inWinePrefix: bottle) == nil)

        // Relative c: -> ../drive_c resolves cleanly.
        let resolvedC = try #require(
            WineRegistryParser.resolveWindowsPath(#"C:\Program Files\Genshin"#, inWinePrefix: bottle)
        )
        #expect(
            CharlotteFileOps.canonicalURL(for: resolvedC)
                == CharlotteFileOps.canonicalURL(for: driveC.appendingPathComponent("Program Files/Genshin"))
        )

        // Windows `..` must clamp at the drive root and never escape into host filesystem paths.
        let clampedC = try #require(
            WineRegistryParser.resolveWindowsPath(#"C:\..\..\..\..\etc\passwd"#, inWinePrefix: bottle)
        )
        #expect(
            CharlotteFileOps.canonicalURL(for: clampedC)
                == CharlotteFileOps.canonicalURL(for: driveC.appendingPathComponent("etc/passwd"))
        )

        // UTF-16 surrogate pair escape decoding (😀 = U+1F600 = D83D DE00).
        #expect(WineRegistryParser.unescapeRegistryString(#"Test_\xD83D\xDE00"#) == "Test_😀")
    }

    @Test func `Parses large user.reg with multi-thousand-line hex blobs in linear time`() {
        var lines: [String] = [
            "WINE REGISTRY Version 2",
            #"[Software\\Microsoft\\UnrelatedBlob] 1735600000"#,
            #""HugeBlob"=hex:00,01,02,03,04,05,06,07,08,09,0a,0b,0c,0d,0e,0f,\"#,
        ]
        for _ in 0..<5_000 {
            lines.append("  00,01,02,03,04,05,06,07,08,09,0a,0b,0c,0d,0e,0f,\\")
        }
        lines.append("  00,01")
        lines.append(#"[Software\\miHoYo\\HYP\\1_1\\hk4e_cn] 1735600000"#)
        lines.append(#""GameInstallPath"="G:\\Genshin Impact\\CN_Game""#)

        let bigReg = lines.joined(separator: "\n")
        let matches = WineRegistryParser.parseGenshinInstallPaths(from: bigReg)
        #expect(matches.count == 1)
        #expect(matches[0].region == .cn)
        #expect(matches[0].windowsPath == #"G:\Genshin Impact\CN_Game"#)
    }

    @Test func `Running process matcher finds Genshin and rejects non-Genshin executables`() {
        let processes: [InspectedProcess] = [
            InspectedProcess(
                pid: 101,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Games\StarRail\StarRail.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-hsr"]
            ),
            InspectedProcess(
                pid: 102,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Games\ZZZ\ZenlessZoneZero.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-zzz"]
            ),
            InspectedProcess(
                pid: 103,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"C:\BH3\BH3.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-bh3"]
            ),
            InspectedProcess(
                pid: 104,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Genshin\BeyondEditor.exe"#, "--game", "GenshinImpact.exe"],
                environment: ["WINEPREFIX": "/tmp/prefix-gi"]
            ),
            InspectedProcess(
                pid: 105,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\PetitPlanet\PetitPlanet.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-pp"]
            ),
            InspectedProcess(
                pid: 106,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Genshin\YuanShen_Data\Plugins\zfgamebrowser.exe"#, "--parent=YuanShen.exe"],
                environment: ["WINEPREFIX": "/tmp/prefix-cn"]
            ),
            InspectedProcess(
                pid: 201,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Genshin Impact\CN_Game\YuanShen.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-cn"]
            ),
            InspectedProcess(
                pid: 202,
                executablePath: "/usr/local/bin/wine",
                arguments: ["wine", #"G:\Genshin Impact\OS_Game\GenshinImpact.exe"#],
                environment: ["WINEPREFIX": "/tmp/prefix-os"]
            ),
        ]

        let matches = ProcessInspector.matchGenshinProcesses(in: processes)
        #expect(matches.count == 2)
        #expect(matches[0].pid == 201)
        #expect(matches[0].region == .cn)
        #expect(matches[1].pid == 202)
        #expect(matches[1].region == .global)
    }

    @Test func `Darwin libproc inspects the current process cleanly`() {
        let pid = getpid()
        let pids = ProcessInspector.listAllPIDs()
        #expect(pids.contains(pid))
        let execPath = ProcessInspector.executablePath(for: pid)
        #expect(execPath != nil)
    }

    @Test func `Full 6-tier discovery anchors strictly to GenshinImpact_Data and YuanShen_Data`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SixTierDiscovery")
        defer { TestFixtures.removeTempDirectory(root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        func makeGameDir(_ relPath: String, dataFolder: String) throws -> URL {
            let dir = root.appendingPathComponent(relPath, isDirectory: true)
            let fontDir = dir.appendingPathComponent(
                "\(dataFolder)/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font",
                isDirectory: true
            )
            let videoDir = dir.appendingPathComponent(
                "\(dataFolder)/StreamingAssets/VideoAssets/StandaloneWindows64",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: fontDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
            return dir
        }

        // Create valid installs for each tier + a decoy StarRail install.
        let tier1Dir = try makeGameDir("Installs/Tier1_OS", dataFolder: "GenshinImpact_Data")
        let tier2Dir = try makeGameDir("Installs/Tier2_CN", dataFolder: "YuanShen_Data")
        let tier3Dir = try makeGameDir("Installs/Tier3_HoYo", dataFolder: "GenshinImpact_Data")
        let tier4Dir = try makeGameDir("Installs/Tier4_CrossOver", dataFolder: "YuanShen_Data")
        let tier5Dir = try makeGameDir("Installs/Tier5_Yaagl", dataFolder: "GenshinImpact_Data")
        let tier6Dir = try makeGameDir("Home/Games/Genshin Impact/CN_Game", dataFolder: "YuanShen_Data")
        let decoyHSR = try makeGameDir("Installs/Decoy_HSR", dataFolder: "StarRail_Data")

        // Tier 2 running process prefix + dosdevices/g:
        let procPrefix = root.appendingPathComponent("Prefixes/ProcPrefix", isDirectory: true)
        let procDos = procPrefix.appendingPathComponent("dosdevices", isDirectory: true)
        try FileManager.default.createDirectory(at: procDos, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: procDos.appendingPathComponent("g:").path,
            withDestinationPath: root.appendingPathComponent("Installs").path
        )

        // Tier 3 HoYoLauncher state.sqlite (with Genshin + decoy HSR row)
        let hoYoDir = appSupport.appendingPathComponent("HoYoLauncher", isDirectory: true)
        try FileManager.default.createDirectory(at: hoYoDir, withIntermediateDirectories: true)
        let dbURL = hoYoDir.appendingPathComponent("state.sqlite", isDirectory: false)
        try createHoYoLauncherTestDB(at: dbURL, rows: [
            ("global:hk4e_global", "global", "hk4e_global", tier3Dir.path, 0),
            ("global:hkrpg_global", "global", "hkrpg_global", decoyHSR.path, 1),
        ])

        // Tier 4 CrossOver bottle with user.reg + dosdevices/g:
        let cxBottle = appSupport.appendingPathComponent("CrossOver/Bottles/miHoYo", isDirectory: true)
        let cxDos = cxBottle.appendingPathComponent("dosdevices", isDirectory: true)
        try FileManager.default.createDirectory(at: cxDos, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: cxDos.appendingPathComponent("g:").path,
            withDestinationPath: root.appendingPathComponent("Installs").path
        )
        let cxReg = #"""
            WINE REGISTRY Version 2
            [Software\\miHoYo\\HYP\\1_1\\hk4e_cn] 1735600000
            "GameInstallPath"="G:\\Tier4_CrossOver"
            """#
        try cxReg.write(to: cxBottle.appendingPathComponent("user.reg"), atomically: true, encoding: .utf8)

        // Tier 5 Yaagl OS .storage/game_install_dir.neustorage
        let yaaglStorage = appSupport.appendingPathComponent("Yaagl OS/.storage", isDirectory: true)
        try FileManager.default.createDirectory(at: yaaglStorage, withIntermediateDirectories: true)
        try tier5Dir.path.write(
            to: yaaglStorage.appendingPathComponent("game_install_dir.neustorage"),
            atomically: true,
            encoding: .utf8
        )

        // Also put Tier 3's path into Yaagl CN aggregator to confirm deduplication preserves Tier 3 priority.
        let hoyoPlayStorage = appSupport.appendingPathComponent("HoYoPlay/.storage", isDirectory: true)
        try FileManager.default.createDirectory(at: hoyoPlayStorage, withIntermediateDirectories: true)
        try "\"\(tier3Dir.path)\"".write(
            to: hoyoPlayStorage.appendingPathComponent("yg_hk4e_os_game_install_dir.neustorage"),
            atomically: true,
            encoding: .utf8
        )

        let discovery = WineGameDiscovery(
            configuration: .init(
                explicitGameDirectory: tier1Dir,
                environment: [:],
                homeDirectory: home,
                applicationSupportDirectory: appSupport,
                runningProcessesProvider: {
                    [
                        InspectedProcess(
                            pid: 999,
                            executablePath: "/usr/local/bin/wine",
                            arguments: ["wine", #"G:\Tier2_CN\YuanShen.exe"#],
                            environment: ["WINEPREFIX": procPrefix.path]
                        ),
                    ]
                }
            )
        )

        let installs = discovery.discoverInstalls()
        #expect(installs.count == 6)
        #expect(installs.map(\.source) == [
            .explicitOverride,
            .runningProcess,
            .hoYoLauncher,
            .crossOver,
            .yaagl,
            .genericWine,
        ])
        #expect(installs.map(\.region) == [.global, .cn, .global, .cn, .global, .cn])
        #expect(installs[0].gameDirectory == CharlotteFileOps.canonicalURL(for: tier1Dir))
        #expect(installs[1].gameDirectory == CharlotteFileOps.canonicalURL(for: tier2Dir))
        #expect(installs[2].gameDirectory == CharlotteFileOps.canonicalURL(for: tier3Dir))
        #expect(installs[3].gameDirectory == CharlotteFileOps.canonicalURL(for: tier4Dir))
        #expect(installs[4].gameDirectory == CharlotteFileOps.canonicalURL(for: tier5Dir))
        #expect(installs[5].gameDirectory == CharlotteFileOps.canonicalURL(for: tier6Dir))
        #expect(installs.allSatisfy { $0.videoDirectory != nil && $0.fontDirectory != nil })

        // Verify decoy StarRail directory is strictly rejected even if explicitly passed.
        #expect(WineGameDiscovery.validateGameDirectory(decoyHSR, source: .explicitOverride) == nil)
    }

    @Test func `Multi-directory explicitGameDirectories discovers CN and Global simultaneously and deduplicates with auto tiers`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "MultiExplicitDiscovery")
        defer { TestFixtures.removeTempDirectory(root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        func makeGameDir(_ relPath: String, dataFolder: String) throws -> URL {
            let dir = root.appendingPathComponent(relPath, isDirectory: true)
            let videoDir = dir.appendingPathComponent(
                "\(dataFolder)/StreamingAssets/VideoAssets/StandaloneWindows64",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
            return dir
        }

        let manualCN = try makeGameDir("Custom/CN_Game", dataFolder: "YuanShen_Data")
        let manualGlobal = try makeGameDir("Custom/OS_Game", dataFolder: "GenshinImpact_Data")
        let autoCN = try makeGameDir("Home/Games/Genshin Impact/CN_Game", dataFolder: "YuanShen_Data")
        let invalidFolder = root.appendingPathComponent("Custom/NotGenshin", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidFolder, withIntermediateDirectories: true)

        // Include duplicate manualCN and overlapping autoCN in explicitGameDirectories.
        let config = WineGameDiscovery.Configuration(
            explicitGameDirectories: [manualCN, manualGlobal, manualCN, invalidFolder],
            environment: [:],
            homeDirectory: home,
            applicationSupportDirectory: appSupport,
            runningProcessesProvider: { [] }
        )
        #expect(config.explicitGameDirectory == manualCN)

        let discovery = WineGameDiscovery(configuration: config)
        let installs = discovery.discoverInstalls()

        #expect(installs.count == 3)
        #expect(installs[0].gameDirectory == CharlotteFileOps.canonicalURL(for: manualCN))
        #expect(installs[0].region == .cn)
        #expect(installs[0].isManual)
        #expect(!installs[0].isAutoDetected)

        #expect(installs[1].gameDirectory == CharlotteFileOps.canonicalURL(for: manualGlobal))
        #expect(installs[1].region == .global)
        #expect(installs[1].isManual)

        #expect(installs[2].gameDirectory == CharlotteFileOps.canonicalURL(for: autoCN))
        #expect(installs[2].region == .cn)
        #expect(installs[2].isAutoDetected)
        #expect(!installs[2].isManual)

        // When a manual directory duplicates an auto-detected path, it deduplicates cleanly (Tier 1 wins).
        let overlapDiscovery = WineGameDiscovery(
            configuration: .init(
                explicitGameDirectories: [autoCN, manualGlobal],
                environment: [:],
                homeDirectory: home,
                applicationSupportDirectory: appSupport,
                runningProcessesProvider: { [] }
            )
        )
        let overlapInstalls = overlapDiscovery.discoverInstalls()
        #expect(overlapInstalls.count == 2)
        #expect(overlapInstalls.allSatisfy { $0.isManual })

        // validateGameDirectory accepts root, *_Data, nested VideoAssets, parent folder, and Wine bottle.
        #expect(WineGameDiscovery.validateGameDirectory(manualCN)?.region == .cn)
        #expect(WineGameDiscovery.validateGameDirectory(manualCN.appendingPathComponent("YuanShen_Data"))?.region == .cn)
        #expect(
            WineGameDiscovery.validateGameDirectory(
                manualGlobal.appendingPathComponent("GenshinImpact_Data/StreamingAssets/VideoAssets/StandaloneWindows64")
            )?.region == .global
        )
        #expect(WineGameDiscovery.validateGameDirectory(invalidFolder) == nil)

        // Parent folder containing both CN_Game and OS_Game resolves both installs.
        let parentInstalls = WineGameDiscovery.validateGameDirectories(
            in: root.appendingPathComponent("Custom", isDirectory: true)
        )
        #expect(parentInstalls.count == 2)
        #expect(Set(parentInstalls.map(\.region)) == [.cn, .global])

        // Parent Wine bottle with drive_c/Program Files/Genshin Impact/Genshin Impact game resolves cleanly.
        let wineBottle = root.appendingPathComponent("Bottles/GenshinBottle", isDirectory: true)
        let driveCGame = wineBottle.appendingPathComponent(
            "drive_c/Program Files/Genshin Impact/Genshin Impact game/GenshinImpact_Data",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: driveCGame, withIntermediateDirectories: true)
        let bottleInstall = try #require(WineGameDiscovery.validateGameDirectory(wineBottle))
        #expect(bottleInstall.region == .global)
        #expect(bottleInstall.winePrefix == CharlotteFileOps.canonicalURL(for: wineBottle))
    }

    private func createHoYoLauncherTestDB(
        at url: URL,
        rows: [(instanceID: String, region: String, biz: String, gameDir: String, order: Int)]
    ) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let createSQL = """
            CREATE TABLE installed_games (
                instance_id TEXT PRIMARY KEY NOT NULL,
                region TEXT NOT NULL,
                biz TEXT NOT NULL,
                game_dir TEXT NOT NULL,
                sidebar_order INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE game_runtime_bindings (
                instance_id TEXT PRIMARY KEY NOT NULL,
                crossover_bottle_name TEXT
            );
            """
        try #require(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)

        for row in rows {
            let insertSQL = "INSERT INTO installed_games (instance_id, region, biz, game_dir, sidebar_order) VALUES (?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            try #require(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, row.instanceID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, row.region, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 3, row.biz, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 4, row.gameDir, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int(stmt, 5, Int32(row.order))
            try #require(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }
}
