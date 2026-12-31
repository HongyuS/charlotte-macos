// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import Foundation
import Testing

@Suite("RecoveredKeysStore (MonsieurVerite Parity)")
struct RecoveredKeysStoreTests {
    @Test
    func `First key creates recovered_keys.json in keys.json schema`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        let store = RecoveredKeysStore(fileURL: fileURL)
        let setAside = try store.add(stem: "Cs_Boy", videoKey: 42)
        #expect(setAside == nil)

        let list = try readList(at: fileURL)
        try #require(list.count == 1)
        #expect((list[0]["videoKey"] as? NSNumber)?.uint64Value == 42)
        #expect(list[0]["videos"] as? [String] == ["Cs_Boy"])
    }

    @Test
    func `Files sharing a key share a single group`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        let store = RecoveredKeysStore(fileURL: fileURL)
        try store.add(stem: "Cs_Boy", videoKey: 42)
        try store.add(stem: "Cs_Girl", videoKey: 42)
        try store.add(stem: "Other", videoKey: 7)

        let list = try readList(at: fileURL)
        try #require(list.count == 2)
        #expect((list[0]["videoKey"] as? NSNumber)?.uint64Value == 42)
        #expect(list[0]["videos"] as? [String] == ["Cs_Boy", "Cs_Girl"])
        #expect((list[1]["videoKey"] as? NSNumber)?.uint64Value == 7)
        #expect(list[1]["videos"] as? [String] == ["Other"])
    }

    @Test
    func `Re-recording a stem moves it rather than duplicating and prunes empty groups`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        let store = RecoveredKeysStore(fileURL: fileURL)
        try store.add(stem: "Cs_Boy", videoKey: 42)
        try store.add(stem: "Cs_Boy", videoKey: 42)
        try store.add(stem: "Cs_Boy", videoKey: 99)

        let list = try readList(at: fileURL)
        try #require(list.count == 1)
        #expect((list[0]["videoKey"] as? NSNumber)?.uint64Value == 99)
        #expect(list[0]["videos"] as? [String] == ["Cs_Boy"])
    }

    @Test
    func `Full 56-bit videoKey above 2^53 preserves exact precision`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeKey: UInt64 = 0x00FF_FFFF_FFFF_FF01 // > 2^53
        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        let store = RecoveredKeysStore(fileURL: fileURL)
        try store.add(stem: "Cs_Large56", videoKey: largeKey)

        let rawText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(rawText.contains("\(largeKey)"))

        // Recording a second stem with the same 56-bit key must match and group cleanly.
        try store.add(stem: "Cs_Large56_B", videoKey: largeKey)
        let list = try readList(at: fileURL)
        try #require(list.count == 1)
        #expect(list[0]["videos"] as? [String] == ["Cs_Large56", "Cs_Large56_B"])
    }

    @Test
    func `Hand-edited group with string videoKey is preserved without failing`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        try Data(#"{"list":[{"videoKey":"42","videos":["Cs_Other"]}]}"#.utf8).write(to: fileURL)

        let store = RecoveredKeysStore(fileURL: fileURL)
        let setAside = try store.add(stem: "Cs_Boy", videoKey: 42)
        #expect(setAside == nil)

        let list = try readList(at: fileURL)
        try #require(list.count == 2)
        #expect(list[0]["videoKey"] as? String == "42")
        #expect((list[1]["videoKey"] as? NSNumber)?.uint64Value == 42)
    }

    @Test(arguments: ["{ not json", "[]"])
    func `Unreadable or non-object file is moved aside to unreadable backup`(corrupt: String) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        try Data(corrupt.utf8).write(to: fileURL)

        let store = RecoveredKeysStore(fileURL: fileURL)
        let setAside = try #require(try store.add(stem: "Cs_Boy", videoKey: 42))

        #expect(setAside.lastPathComponent.hasPrefix("recovered_keys.unreadable-"))
        #expect(setAside.lastPathComponent.hasSuffix(".json"))
        #expect(try String(contentsOf: setAside, encoding: .utf8) == corrupt)

        let list = try readList(at: fileURL)
        try #require(list.count == 1)

        // Subsequent add succeeds with nil setAside.
        #expect(try store.add(stem: "Cs_Girl", videoKey: 7) == nil)
    }

    @Test
    func `lookupVideoKey and lookupDecryptionKey read persisted entries and tolerate missing or corrupt files`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("recovered_keys.json")
        let store = RecoveredKeysStore(fileURL: fileURL)

        #expect(store.lookupVideoKey(forStem: "Cs_Boy") == nil)

        try store.add(stem: "Cs_Boy", videoKey: 0x0012_3456_789A_BCDE)
        #expect(store.lookupVideoKey(forStem: "Cs_Boy") == 0x0012_3456_789A_BCDE)
        #expect(store.lookupVideoKey(forStem: "Cs_Other") == nil)
        let record = try #require(store.lookupDecryptionKey(forStem: "Cs_Boy"))
        #expect(record.aesKey == nil)

        // Corrupt JSON returns nil safely without modifying disk.
        try Data("{ invalid".utf8).write(to: fileURL)
        #expect(store.lookupVideoKey(forStem: "Cs_Boy") == nil)
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{ invalid")
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-keys-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readList(at url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(obj["list"] as? [[String: Any]])
    }
}
