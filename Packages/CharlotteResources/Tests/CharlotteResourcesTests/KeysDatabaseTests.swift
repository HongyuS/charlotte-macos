import Foundation
import Testing
@testable import CharlotteResources

@Suite("KeysDatabase")
struct KeysDatabaseTests {
    private static let aesHex = "f9e9e1c5cf3a68deffa0a4d3df665836"
    private static let aesBytes = Data([
        0xF9, 0xE9, 0xE1, 0xC5, 0xCF, 0x3A, 0x68, 0xDE,
        0xFF, 0xA0, 0xA4, 0xD3, 0xDF, 0x66, 0x58, 0x36,
    ])
    private static let streamKeyOf5 = CutsceneKeyRecord(combined: 5, aesKey: aesBytes)

    private static let flatKeysJSON = Data("""
        {"list": [{"version": "2.0", "videoKey": 111, "videos": ["Cs_A", "Cs_B"]}]}
        """.utf8)

    private static let groupedKeysJSON = Data("""
        {"list": [{"version": "5.3", "videoGroups": [{"videoKey": 222, "videos": ["Cs_C"]}]}]}
        """.utf8)

    private static let upstreamWithNewKeyJSON = Data("""
        {"list": [
          {"version": "2.0", "videoKey": 111, "videos": ["Cs_A", "Cs_B"]},
          {"videoKey": 333, "videos": ["Cs_New", "Cs_New2"]}
        ]}
        """.utf8)

    private static let streamKeysJSON = Data("""
        {"list": [{
          "version": "7.1",
          "videoGroups": [
            {"audioKey": 5, "aesKey": "\(aesHex)", "videos": ["Cs_Both"]},
            {"audioKey": 6, "videos": ["Cs_AudioOnly"]}
          ]
        }]}
        """.utf8)

    // MARK: - Filename Key Derivation (Upstream Parity)

    @Test(arguments: [
        ("Cs_NodKrai_AQ60161901_BSHMO_Boy", UInt64(24_858_672_235_870_171)),
        ("MDAQ001_OPNew_Part1", UInt64(2_180_990)),
        ("MDAQ001_OPNew_Part2_PlayerBoy", UInt64(2_180_990)),
        ("MDAQ001_OPNew_Part2_PlayerGirl", UInt64(2_180_990)),
    ])
    func `Calculates exact filename key for real cutscenes and MDAQ001_OP remaps`(
        stem: String,
        expected: UInt64
    ) {
        #expect(KeysCatalog.calculateKeyFromFilename(stem) == expected)
    }

    @Test func `wrapKey replaces zero with 1 << 56`() {
        #expect(KeysCatalog.wrapKey(0) == (1 << 56))
        #expect(KeysCatalog.wrapKey(1 << 56) == (1 << 56))
        #expect(KeysCatalog.wrapKey(42) == 42)
    }

    @Test func `Finds video keys and versions across flat and grouped entries`() throws {
        let flat = try KeysCatalog(jsonData: Self.flatKeysJSON)
        let grouped = try KeysCatalog(jsonData: Self.groupedKeysJSON)

        #expect(flat.findVideoKey(forStem: "Cs_B") == 111)
        #expect(grouped.findVideoKey(forStem: "Cs_C") == 222)
        #expect(flat.findVideoKey(forStem: "Cs_X") == nil)
        #expect(grouped.findVideoKey(forStem: "Cs_X") == nil)
        #expect(KeysCatalog.empty.findVideoKey(forStem: "Cs_A") == nil)

        #expect(flat.findVersion(forStem: "Cs_B") == "2.0")
        #expect(grouped.findVersion(forStem: "Cs_C") == "5.3")
        #expect(flat.findVersion(forStem: "Cs_X") == nil)
    }

    // MARK: - Strict ASCII Validation (Rejects Fullwidth & Malformed Manual Keys)

    @Test func `Manual key accepts valid ASCII decimal and audioKey:aesHexKey`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysManual")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        let forbid = MockHTTPTransport { _ in
            Issue.record("Network must not be called for manual keys")
            throw URLError(.cancelled)
        }

        let videoDB = KeysDatabase(paths: paths, manualKey: "42", http: forbid)
        #expect(try await videoDB.videoKey(forStem: "Cs_Anything") == 42)

        let streamDB = KeysDatabase(paths: paths, manualKey: "5 : \(Self.aesHex)", http: forbid)
        #expect(try await streamDB.streamKeys(forStem: "Cs_Anything") == Self.streamKeyOf5)
    }

    @Test(arguments: [
        "5:\(aesHex)",           // stream key passed for pre-7.1
        "-42",                   // negative integer
        "１２３４５",             // Unicode fullwidth digits MUST be rejected
        "42abc",                 // trailing non-digits
        "",                      // empty
    ])
    func `Rejects malformed and non-ASCII manual videoKey values`(badKey: String) async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysBadVideo")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        let db = KeysDatabase(paths: paths, manualKey: badKey)

        await #expect(throws: KeysError.self) {
            _ = try await db.videoKey(forStem: "Cs_A")
        }
    }

    @Test(arguments: [
        "12345",                                    // missing colon / AES key
        "5:abcd",                                   // short AES key
        "-5:\(aesHex)",                             // negative audioKey
        "５:\(aesHex)",                              // fullwidth decimal digit in audioKey
        "5:ｆ９ｅ９ｅ１ｃ５ｃｆ３ａ６８ｄｅｆｆａ０ａ４ｄ３ｄｆ６６５８３６", // fullwidth hex digits MUST be rejected
        "5:g9e9e1c5cf3a68deffa0a4d3df665836",       // non-hex 'g'
        "\(KeysCatalog.keyMask + 1):\(aesHex)",     // audioKey exceeds 56-bit KEY_MASK
    ])
    func `Rejects malformed and non-ASCII manual stream key values`(badKey: String) async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysBadStream")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        let db = KeysDatabase(paths: paths, manualKey: badKey)

        await #expect(throws: KeysError.self) {
            _ = try await db.streamKeys(forStem: "Cs_A")
        }
    }

    // MARK: - Local Cache, Corrupt Preservation & Upstream Sync

    @Test func `Local hit skips network and computes combined decryptionKey`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysLocal")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        try CharlotteFileOps.writeAtomically(Self.flatKeysJSON, to: paths.keysFileURL)

        let forbid = MockHTTPTransport { _ in
            Issue.record("Network should not be contacted on local hit")
            throw URLError(.notConnectedToInternet)
        }
        let db = KeysDatabase(paths: paths, http: forbid)
        #expect(try await db.videoKey(forStem: "Cs_A") == 111)

        let combined = (KeysCatalog.calculateKeyFromFilename("Cs_A") + 111) & KeysCatalog.keyMask
        #expect(try await db.decryptionKey(forStem: "Cs_A") == CutsceneKeyRecord(combined: combined))
    }

    @Test func `Stream keys require both audioKey and aesKey`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysStream")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        try CharlotteFileOps.writeAtomically(Self.streamKeysJSON, to: paths.keysFileURL)

        let offline = MockHTTPTransport { _ in throw URLError(.notConnectedToInternet) }
        let db = KeysDatabase(paths: paths, http: offline)
        #expect(try await db.streamKeys(forStem: "Cs_Both") == Self.streamKeyOf5)
        #expect(try await db.streamKeys(forStem: "Cs_AudioOnly") == nil)
    }

    @Test func `Missing local file is fetched and atomically saved creating nested parent dirs`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysBootstrap")
        defer { TestFixtures.removeTempDirectory(root) }
        let nestedData = root.appendingPathComponent("Deep/Nested/Charlotte", isDirectory: true)
        let paths = CharlottePaths(dataDirectory: nestedData, cacheDirectory: root)

        let http = MockHTTPTransport { _ in HTTPResponse(statusCode: 200, data: Self.flatKeysJSON) }
        let db = KeysDatabase(paths: paths, http: http)
        #expect(try await db.videoKey(forStem: "Cs_A") == 111)
        #expect(try Data(contentsOf: paths.keysFileURL) == Self.flatKeysJSON)
    }

    @Test func `Hand-edited malformed local keys.json is preserved untouched without network fetch`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysCorrupt")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        let broken = Data(#"{"list": [{"videoKey": 111, "videos": ["Cs_A"]},]}"#.utf8)
        try CharlotteFileOps.writeAtomically(broken, to: paths.keysFileURL)

        let forbid = MockHTTPTransport { _ in
            Issue.record("Must not fetch upstream when local keys.json is corrupt")
            throw URLError(.cancelled)
        }
        let db = KeysDatabase(paths: paths, http: forbid)
        #expect(try await db.videoKey(forStem: "Cs_A") == nil)
        #expect(await db.isLocalFileCorrupt)
        #expect(await db.checkForUpdate() == .localFileCorrupt)
        #expect(try Data(contentsOf: paths.keysFileURL) == broken)
    }

    @Test func `Unreadable existing keys.json is protected from upstream overwrite`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysUnreadable")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        // Create a directory at keys.json so fileExists is true while Data(contentsOf:) fails.
        try FileManager.default.createDirectory(at: paths.keysFileURL, withIntermediateDirectories: true)

        let forbid = MockHTTPTransport { _ in
            Issue.record("Must not fetch upstream when existing keys.json is unreadable")
            throw URLError(.cancelled)
        }
        let db = KeysDatabase(paths: paths, http: forbid)
        #expect(try await db.videoKey(forStem: "Cs_A") == nil)
        #expect(await db.isLocalFileCorrupt)
        #expect(await db.checkForUpdate() == .localFileCorrupt)
    }

    @Test func `Corrupt upstream keys.json is non-fatal and leaves lookup as nil`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysBrokenUpstream")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(dataDirectory: root, cacheDirectory: root)
        try CharlotteFileOps.writeAtomically(Self.flatKeysJSON, to: paths.keysFileURL)

        let brokenUpstream = MockHTTPTransport { _ in
            HTTPResponse(statusCode: 200, data: Data("{not json".utf8))
        }
        let db = KeysDatabase(paths: paths, http: brokenUpstream) { _ in
            Issue.record("Should not prompt on malformed upstream JSON")
            return true
        }
        #expect(try await db.videoKey(forStem: "Cs_X") == nil)
    }

    @Test func `Upstream update prompt accepted once and declined once`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "KeysUpdate")
        defer { TestFixtures.removeTempDirectory(root) }
        let pathsA = CharlottePaths(dataDirectory: root.appendingPathComponent("A"), cacheDirectory: root)
        try CharlotteFileOps.writeAtomically(Self.flatKeysJSON, to: pathsA.keysFileURL)

        actor PromptCounter {
            var count = 0
            func bump() { count += 1 }
        }
        let counterAccept = PromptCounter()
        let http = MockHTTPTransport { _ in HTTPResponse(statusCode: 200, data: Self.upstreamWithNewKeyJSON) }
        let acceptDB = KeysDatabase(paths: pathsA, http: http) { _ in
            await counterAccept.bump()
            return true
        }
        #expect(try await acceptDB.videoKey(forStem: "Cs_New") == 333)
        #expect(try await acceptDB.videoKey(forStem: "Cs_New2") == 333)
        #expect(await counterAccept.count == 1)
        #expect(try Data(contentsOf: pathsA.keysFileURL) == Self.upstreamWithNewKeyJSON)

        let pathsB = CharlottePaths(dataDirectory: root.appendingPathComponent("B"), cacheDirectory: root)
        try CharlotteFileOps.writeAtomically(Self.flatKeysJSON, to: pathsB.keysFileURL)
        let counterDecline = PromptCounter()
        let declineDB = KeysDatabase(paths: pathsB, http: http) { _ in
            await counterDecline.bump()
            return false
        }
        #expect(try await declineDB.videoKey(forStem: "Cs_New") == nil)
        #expect(try await declineDB.videoKey(forStem: "Cs_New2") == nil)
        #expect(await counterDecline.count == 1)
        #expect(try Data(contentsOf: pathsB.keysFileURL) == Self.flatKeysJSON)
    }
}
