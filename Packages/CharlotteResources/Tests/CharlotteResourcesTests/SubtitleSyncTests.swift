import Foundation
import Testing
@testable import CharlotteResources

@Suite("SubtitleSyncManager")
struct SubtitleSyncTests {
    private static let archiveRoot = "animegamedata2-main-Subtitle"
    private static let gitLabCommitsPrefix = "https://gitlab.com/api/"
    private static let gitLabArchivePrefix = "https://gitlab.com/Dimbreath/"
    private static let gitHubCommitsPrefix = "https://api.github.com/repos/DimbreathBot/AnimeGameData/commits"
    private static let gitHubTreePrefix = "https://api.github.com/repos/DimbreathBot/AnimeGameData/git/trees/"
    private static let gitHubRawPrefix = "https://raw.githubusercontent.com/DimbreathBot/AnimeGameData/abc123/"

    @Test(arguments: ["Cs_A_Boy", "Cs_A_Girl"])
    func `Gendered video stems fall back to shared subtitle`(stem: String) throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubFallback")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let shared = SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_A", language: .en)
        try CharlotteFileOps.writeAtomically(Data(), to: shared)

        #expect(SubtitleSyncManager.localSubtitlePath(in: paths, stem: stem, language: .en) == shared)
        #expect(SubtitleSyncManager.localSubtitlePath(in: paths, stem: stem, language: .kr) == nil)
    }

    @Test(arguments: [
        ("Cs_4131904_HaiDaoChuXian_Boy", "Cs_Activity_4001103_Summertime_Boy"),
        ("Cs_4131904_HaiDaoChuXian_Girl", "Cs_Activity_4001103_Summertime_Girl"),
        ("Cs_200211_WanYeXianVideo", "Cs_DQAQ200211_WanYeXianVideo"),
        ("Cs_MD_EQ4002802_WinterCampAlbedoConfront", "Cs_MD_EQ4002802_WinterCampAlbedoConfront_Boy"),
    ])
    func `Applies exact upstream BASENAME_FIXES mappings`(
        usmStem: String,
        expectedSubtitleStem: String
    ) throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubBasenameFix")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let target = SubtitleSyncManager.subtitlePath(in: paths, name: expectedSubtitleStem, language: .en)
        try CharlotteFileOps.writeAtomically(Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8), to: target)

        #expect(SubtitleSyncManager.localSubtitlePath(in: paths, stem: usmStem, language: .en) == target)
    }

    @Test func `Corrupt sync marker is tolerated and empty GitLab commits array errors cleanly`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubMarker")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let marker = paths.subtitlesDirectory.appendingPathComponent(".sync.json")
        try CharlotteFileOps.writeAtomically(Data("not json".utf8), to: marker)

        let http = MockHTTPTransport { url in
            if url.absoluteString.hasPrefix(Self.gitLabCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data("[]".utf8))
            }
            throw URLError(.cannotConnectToHost)
        }
        let manager = SubtitleSyncManager(paths: paths, http: http)
        #expect(await manager.storedCommit() == "")
        await #expect(throws: SubtitleSyncError.self) {
            _ = try await manager.fetchGitLabCommit()
        }
    }

    @Test func `GitLab sync writes files, filters zip-slip entries, and skips when up to date`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubGitLab")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let stale = SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_A", language: .en)
        try CharlotteFileOps.writeAtomically(Data("old".utf8), to: stale)

        let zipData = TestFixtures.makeZip([
            .init(name: "\(Self.archiveRoot)/Subtitle/EN/Cs_A_EN.srt", data: Data("english".utf8)),
            .init(name: "\(Self.archiveRoot)/Subtitle/JP/Cs_A_JP.srt", data: Data("japanese".utf8)),
            .init(name: "\(Self.archiveRoot)/Subtitle/EN/notes.txt", data: Data("ignored".utf8)),
            .init(name: "\(Self.archiveRoot)/README.md", data: Data("ignored".utf8)),
            .init(name: "\(Self.archiveRoot)/Subtitle/../evil.srt", data: Data("zip-slip".utf8)),
        ])

        let http = MockHTTPTransport { url in
            if url.absoluteString.hasPrefix(Self.gitLabCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"id": "abc123"}]"#.utf8))
            }
            if url.absoluteString.hasPrefix(Self.gitLabArchivePrefix) {
                return HTTPResponse(statusCode: 200, data: zipData)
            }
            throw URLError(.cannotConnectToHost)
        }

        let manager = SubtitleSyncManager(paths: paths, http: http)
        let outcome = await manager.sync()

        #expect(outcome == .synced(source: .gitLab, commit: "abc123", filesWritten: 2))
        #expect(try Data(contentsOf: stale) == Data("english".utf8))
        #expect(try Data(contentsOf: SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_A", language: .jp)) == Data("japanese".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("evil.srt").path))
        #expect(!FileManager.default.fileExists(atPath: paths.subtitlesDirectory.appendingPathComponent("EN/notes.txt").path))
        #expect(await manager.storedCommit() == "abc123")

        // Second sync sees matching commit and skips downloading the archive.
        let second = await manager.sync()
        #expect(second == .upToDate(source: .gitLab, commit: "abc123"))
        let urls = await http.recordedURLs()
        #expect(urls.count == 3) // 1 commit + 1 archive + 1 commit check
    }

    @Test func `GitLab failure falls back to GitHub mirror with exact Git blob SHA-1 incremental diff`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubGitHub")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let existing = SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_A", language: .en)
        try CharlotteFileOps.writeAtomically(Data("same".utf8), to: existing)

        // Exact git hash-object SHA-1 for b"same" matching upstream test_subtitles.py.
        #expect(SubtitleSyncManager.gitBlobSHA1(of: Data("same".utf8)) == "5a66c000ab56fb7018b5ec24cdb24c94c00e2142")

        let treeJSON = Data("""
            {"tree": [
              {"path": "EN", "type": "tree", "sha": "\(String(repeating: "0", count: 40))"},
              {"path": "EN/Cs_A_EN.srt", "type": "blob", "sha": "5a66c000ab56fb7018b5ec24cdb24c94c00e2142"},
              {"path": "EN/Cs_B_EN.srt", "type": "blob", "sha": "\(String(repeating: "1", count: 40))"}
            ]}
            """.utf8)

        let http = MockHTTPTransport { url in
            let s = url.absoluteString
            if s.hasPrefix(Self.gitHubCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"sha": "abc123"}]"#.utf8))
            }
            if s.hasPrefix(Self.gitHubTreePrefix) {
                return HTTPResponse(statusCode: 200, data: treeJSON)
            }
            if s.hasPrefix(Self.gitHubRawPrefix) {
                return HTTPResponse(statusCode: 200, data: Data("new".utf8))
            }
            throw URLError(.cannotConnectToHost)
        }

        let manager = SubtitleSyncManager(paths: paths, http: http)
        let outcome = await manager.sync()

        #expect(outcome == .synced(source: .gitHubMirror, commit: "abc123", filesWritten: 1))
        let downloaded = (await http.recordedURLs()).map(\.absoluteString).filter { $0.hasPrefix(Self.gitHubRawPrefix) }
        #expect(downloaded == ["\(Self.gitHubRawPrefix)Subtitle/EN/Cs_B_EN.srt"])
        #expect(try Data(contentsOf: existing) == Data("same".utf8))
        #expect(try Data(contentsOf: SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_B", language: .en)) == Data("new".utf8))
        #expect(await manager.storedCommit() == "abc123")
    }

    @Test func `Partial GitHub mirror sync resumes only remaining files and does not write marker on failure`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubResume")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let newBlobSHA = SubtitleSyncManager.gitBlobSHA1(of: Data("new".utf8))
        #expect(newBlobSHA == "3e5126c4e761fd09582fc517918a1601b218dff0")

        let treeJSON = Data("""
            {"tree": [
              {"path": "EN/Cs_A_EN.srt", "type": "blob", "sha": "\(newBlobSHA)"},
              {"path": "EN/Cs_B_EN.srt", "type": "blob", "sha": "\(newBlobSHA)"}
            ]}
            """.utf8)

        let fileAURL = "\(Self.gitHubRawPrefix)Subtitle/EN/Cs_A_EN.srt"
        let fileBURL = "\(Self.gitHubRawPrefix)Subtitle/EN/Cs_B_EN.srt"

        let firstHTTP = MockHTTPTransport { url in
            let s = url.absoluteString
            if s.hasPrefix(Self.gitHubCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"sha": "abc123"}]"#.utf8))
            }
            if s.hasPrefix(Self.gitHubTreePrefix) {
                return HTTPResponse(statusCode: 200, data: treeJSON)
            }
            if s == fileAURL {
                return HTTPResponse(statusCode: 200, data: Data("new".utf8))
            }
            throw URLError(.networkConnectionLost)
        }

        let manager1 = SubtitleSyncManager(paths: paths, http: firstHTTP, maxConcurrentDownloads: 1)
        let firstOutcome = await manager1.sync()
        if case .failed = firstOutcome {
            // Expected failure on Cs_B_EN.srt
        } else {
            Issue.record("Expected partial failure outcome, got \(firstOutcome)")
        }
        #expect(try Data(contentsOf: SubtitleSyncManager.subtitlePath(in: paths, name: "Cs_A", language: .en)) == Data("new".utf8))
        #expect(await manager1.storedCommit() == "")

        // Second run should only download Cs_B_EN.srt because Cs_A_EN.srt already matches git blob SHA-1.
        let secondHTTP = MockHTTPTransport { url in
            let s = url.absoluteString
            if s.hasPrefix(Self.gitHubCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"sha": "abc123"}]"#.utf8))
            }
            if s.hasPrefix(Self.gitHubTreePrefix) {
                return HTTPResponse(statusCode: 200, data: treeJSON)
            }
            if s == fileBURL {
                return HTTPResponse(statusCode: 200, data: Data("new".utf8))
            }
            throw URLError(.cannotConnectToHost)
        }

        let manager2 = SubtitleSyncManager(paths: paths, http: secondHTTP)
        let secondOutcome = await manager2.sync()
        #expect(secondOutcome == .synced(source: .gitHubMirror, commit: "abc123", filesWritten: 1))
        let rawRequests = (await secondHTTP.recordedURLs()).map(\.absoluteString).filter { $0.hasPrefix(Self.gitHubRawPrefix) }
        #expect(rawRequests == [fileBURL])
        #expect(await manager2.storedCommit() == "abc123")
    }

    @Test func `Empty GitLab archive and write failure both skip writing .sync.json`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubEmptyWriteFail")
        defer { TestFixtures.removeTempDirectory(root) }

        // 1. Empty archive (no .srt files)
        let pathsA = CharlottePaths(dataDirectory: root.appendingPathComponent("A"), cacheDirectory: root)
        let emptyZip = TestFixtures.makeZip([
            .init(name: "\(Self.archiveRoot)/README.md", data: Data("no srt".utf8)),
        ])
        let httpA = MockHTTPTransport { url in
            if url.absoluteString.hasPrefix(Self.gitLabCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"id": "abc123"}]"#.utf8))
            }
            return HTTPResponse(statusCode: 200, data: emptyZip)
        }
        let managerA = SubtitleSyncManager(paths: pathsA, http: httpA)
        #expect(await managerA.sync() == .emptyArchive(source: .gitLab))
        #expect(await managerA.storedCommit() == "")

        // 2. Write failure because destination is a directory
        let pathsB = CharlottePaths(dataDirectory: root.appendingPathComponent("B"), cacheDirectory: root)
        let collidingDir = SubtitleSyncManager.subtitlePath(in: pathsB, name: "Cs_B", language: .en)
        try FileManager.default.createDirectory(at: collidingDir, withIntermediateDirectories: true)
        let zipB = TestFixtures.makeZip([
            .init(name: "\(Self.archiveRoot)/Subtitle/EN/Cs_A_EN.srt", data: Data("ok".utf8)),
            .init(name: "\(Self.archiveRoot)/Subtitle/EN/Cs_B_EN.srt", data: Data("fail".utf8)),
        ])
        let httpB = MockHTTPTransport { url in
            if url.absoluteString.hasPrefix(Self.gitLabCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"id": "abc123"}]"#.utf8))
            }
            if url.absoluteString.hasPrefix(Self.gitLabArchivePrefix) {
                return HTTPResponse(statusCode: 200, data: zipB)
            }
            throw URLError(.cannotConnectToHost)
        }
        let managerB = SubtitleSyncManager(paths: pathsB, http: httpB)
        if case .failed = await managerB.sync() {
            // Expected failure
        } else {
            Issue.record("Expected failure on destination directory collision")
        }
        #expect(await managerB.storedCommit() == "")
    }

    @Test func `Cancellation during sync returns cancelled without writing .sync.json`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubCancel")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let http = MockHTTPTransport { _ in
            throw CancellationError()
        }
        let manager = SubtitleSyncManager(paths: paths, http: http)
        let outcome = await manager.sync()
        #expect(outcome == .cancelled)
        #expect(await manager.storedCommit() == "")
    }

    @Test func `Malformed remote GitHub commit token throws unexpectedResponse instead of crashing URL construction`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "SubBadCommit")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)

        let http = MockHTTPTransport { url in
            if url.absoluteString.hasPrefix(Self.gitHubCommitsPrefix) {
                return HTTPResponse(statusCode: 200, data: Data(#"[{"sha": "bad commit/../../evil"}]"#.utf8))
            }
            throw URLError(.cannotConnectToHost)
        }
        let manager = SubtitleSyncManager(paths: paths, http: http)
        await #expect(throws: SubtitleSyncError.self) {
            _ = try await manager.fetchGitHubCommit()
        }
    }
}
