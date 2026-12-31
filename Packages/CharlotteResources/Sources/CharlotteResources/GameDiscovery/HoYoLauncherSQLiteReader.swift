import Foundation
import SQLite3

/// A Genshin Impact installation row read strictly read-only from HoYoLauncher's `state.sqlite`.
public struct HoYoLauncherGameEntry: Sendable, Equatable, Hashable {
    public let instanceID: String
    public let region: GameRegion
    public let biz: String
    public let gameDirectoryPath: String
    public let crossOverBottleName: String?

    public init(
        instanceID: String,
        region: GameRegion,
        biz: String,
        gameDirectoryPath: String,
        crossOverBottleName: String?
    ) {
        self.instanceID = instanceID
        self.region = region
        self.biz = biz
        self.gameDirectoryPath = gameDirectoryPath
        self.crossOverBottleName = crossOverBottleName
    }
}

/// Strictly read-only C SQLite3 reader (`SQLITE_OPEN_READONLY`) for
/// `~/Library/Application Support/HoYoLauncher/state.sqlite`.
public enum HoYoLauncherSQLiteReader: Sendable {
    /// Reads installed Genshin Impact (`hk4e_cn` and `hk4e_global`) rows without ever modifying
    /// or creating the database file.
    public static func readGenshinEntries(from databaseURL: URL) -> [HoYoLauncherGameEntry] {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return []
        }

        if let entries = openAndQuery(path: databaseURL.path, flags: SQLITE_OPEN_READONLY) {
            return entries
        }

        // Fallback for WAL databases on read-only media/directories where SQLite cannot open -shm.
        var encoded = databaseURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? databaseURL.path
        encoded = encoded.replacingOccurrences(of: "?", with: "%3F").replacingOccurrences(of: "#", with: "%23")
        let immutableURI = "file:\(encoded)?mode=ro&immutable=1"
        return openAndQuery(path: immutableURI, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) ?? []
    }

    private static func openAndQuery(path: String, flags: Int32) -> [HoYoLauncherGameEntry]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 200)

        let joinSQL = """
            SELECT ig.instance_id, ig.region, ig.biz, ig.game_dir, grb.crossover_bottle_name
            FROM installed_games ig
            LEFT JOIN game_runtime_bindings grb ON grb.instance_id = ig.instance_id
            WHERE ig.biz IN ('hk4e_cn', 'hk4e_global')
            ORDER BY ig.sidebar_order ASC, ig.instance_id ASC
            """

        if let rows = executeQuery(db: db, sql: joinSQL, hasBottleColumn: true) {
            return rows
        }

        let fallbackSQL = """
            SELECT instance_id, region, biz, game_dir
            FROM installed_games
            WHERE biz IN ('hk4e_cn', 'hk4e_global')
            ORDER BY instance_id ASC
            """
        return executeQuery(db: db, sql: fallbackSQL, hasBottleColumn: false)
    }

    private static func executeQuery(
        db: OpaquePointer,
        sql: String,
        hasBottleColumn: Bool
    ) -> [HoYoLauncherGameEntry]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var entries: [HoYoLauncherGameEntry] = []
        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_ROW {
                guard let instanceID = columnText(stmt, index: 0),
                      let biz = columnText(stmt, index: 2),
                      let gameDir = columnText(stmt, index: 3),
                      !gameDir.isEmpty
                else {
                    continue
                }
                let region: GameRegion
                switch biz {
                case "hk4e_cn":
                    region = .cn
                case "hk4e_global":
                    region = .global
                default:
                    continue
                }
                let bottle = hasBottleColumn ? columnText(stmt, index: 4) : nil
                entries.append(
                    HoYoLauncherGameEntry(
                        instanceID: instanceID,
                        region: region,
                        biz: biz,
                        gameDirectoryPath: gameDir,
                        crossOverBottleName: bottle
                    )
                )
            } else if stepResult == SQLITE_DONE {
                break
            } else {
                return nil
            }
        }
        return entries
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cString)
    }
}
