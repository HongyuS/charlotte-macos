import Foundation
import Testing
@testable import CharlotteResources

@Suite("AssetManager")
struct AssetManagerTests {
    @Test func `Bundled cards-manifest.json contains 183 verified entries and 8 card stems with zero game data`() throws {
        let manifest = try CardsManifest.loadBundled()

        #expect(manifest.schemaVersion == 1)
        #expect(manifest.upstreamRepo == "The-Steambird/charlotte")
        #expect(manifest.upstreamCommit.count == 40)
        #expect(manifest.files.count == 183)
        #expect(manifest.supportedStems.count == 8)
        #expect(manifest.totalBytes == 64_678_787)
        #expect(manifest.files.reduce(0) { $0 + $1.size } == manifest.totalBytes)

        for entry in manifest.files {
            #expect(ArchiveExtractor.validateArchivePath(entry.path))
            #expect(entry.size > 0)
            #expect(entry.sha256.utf8.count == 64)
            #expect(entry.sha256.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        }

        // Pre-flight check strips _Boy/_Girl suffixes and matches only supported card stems.
        #expect(manifest.requiresCardAssets(forStems: ["Cs_ZD_AQ70091101_ED_Boy"]))
        #expect(manifest.requiresCardAssets(forStems: ["Cs_Natlan_AQ50030601_HDD"]))
        #expect(!manifest.requiresCardAssets(forStems: ["MDAQ001_OPNew_Part1", "Cs_Unrelated_Girl"]))
        #expect(
            manifest.matchingCardStems(forStems: ["Cs_ZD_AQ70091101_ED_Boy", "Cs_ZD_AQ70091101_ED_Girl", "Cs_Other"])
                == ["Cs_ZD_AQ70091101_ED"]
        )
    }

    @Test func `Installs verified tar.gz cards archive atomically and reports disk usage`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsInstall")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        let cardJSON = Data(#"{"first": 10, "frames": []}"#.utf8)
        let texNPZ = Data([0x50, 0x4B, 0x05, 0x06] + Array(repeating: UInt8(0), count: 18))

        let manifest = CardsManifest(
            upstreamRepo: "The-Steambird/charlotte",
            upstreamCommit: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: ["Cs_Test_Card"],
            totalBytes: cardJSON.count + texNPZ.count,
            files: [
                .init(path: "Cs_Test_Card.json", size: cardJSON.count, sha256: AssetManager.sha256Hex(of: cardJSON)),
                .init(path: "textures/tex0.npz", size: texNPZ.count, sha256: AssetManager.sha256Hex(of: texNPZ)),
            ]
        )

        let tarGz = try TestFixtures.makeTarGz([
            .init(name: "charlotte-aaaa/README.md", data: Data("ignored".utf8)),
            .init(name: "charlotte-aaaa/cards/data/Cs_Test_Card.json", data: cardJSON),
            .init(name: "charlotte-aaaa/cards/data/textures/tex0.npz", data: texNPZ),
        ])
        let archiveFile = root.appendingPathComponent("cards.tar.gz")
        try tarGz.write(to: archiveFile)

        let manager = try AssetManager(paths: paths, manifest: manifest, minimumFreeSpaceMultiplier: 0)
        #expect(await manager.verifyInstalledCards() == .notInstalled)

        let status = try await manager.installCardAssetsFromLocalArchive(archiveFile)
        if case .installed(let commit, let cutsceneCount, let fileCount, let diskBytes) = status {
            #expect(commit == manifest.upstreamCommit)
            #expect(cutsceneCount == 1)
            #expect(fileCount == 2)
            #expect(diskBytes > Int64(manifest.totalBytes))
            #expect(status.cutsceneCount == 1)
            #expect(status.fileCount == 2)
            #expect(status.diskUsageBytes == diskBytes)
        } else {
            Issue.record("Expected .installed status, got \(status)")
        }

        let verified = await manager.verifyInstalledCards()
        if case .installed(let commit, let cutsceneCount, let fileCount, _) = verified {
            #expect(commit == manifest.upstreamCommit)
            #expect(cutsceneCount == 1)
            #expect(fileCount == 2)
        } else {
            Issue.record("Expected verified .installed status, got \(verified)")
        }

        let usage = await manager.diskUsageSummary()
        #expect((usage.bytesByPack[.cards] ?? 0) >= Int64(manifest.totalBytes))

        try await manager.removeAssetPack(.cards)
        #expect(await manager.verifyInstalledCards() == .notInstalled)
    }

    @Test func `Rejects path traversal and symlink entries in both tar.gz and zip while preserving existing install`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsSecurity")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        let goodData = Data("valid-card-content".utf8)
        let manifest = CardsManifest(
            upstreamRepo: "The-Steambird/charlotte",
            upstreamCommit: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: ["Cs_Test"],
            totalBytes: goodData.count,
            files: [
                .init(path: "Cs_Test.json", size: goodData.count, sha256: AssetManager.sha256Hex(of: goodData)),
            ]
        )

        let manager = try AssetManager(paths: paths, manifest: manifest, minimumFreeSpaceMultiplier: 0)

        // Seed a valid existing installation that MUST remain untouched on every malicious archive attempt.
        let validArchive = root.appendingPathComponent("valid.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/Cs_Test.json", data: goodData),
        ]).write(to: validArchive)
        _ = try await manager.installCardAssetsFromLocalArchive(validArchive)

        // 1. tar.gz with path traversal (`..`)
        let traversalTar = root.appendingPathComponent("traversal.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/../../escaped.txt", data: Data("evil".utf8)),
            .init(name: "repo/cards/data/Cs_Test.json", data: goodData),
        ]).write(to: traversalTar)

        let traversalErr = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(traversalTar)
        }
        if case .unsafeArchivePath = traversalErr {
            // Expected
        } else {
            Issue.record("Expected unsafeArchivePath for tar traversal, got \(String(describing: traversalErr))")
        }

        // 2. tar.gz with symlink entry (typeflag '2')
        let symlinkTar = root.appendingPathComponent("symlink.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/link.json", typeFlag: UInt8(ascii: "2"), linkName: "/etc/passwd"),
            .init(name: "repo/cards/data/Cs_Test.json", data: goodData),
        ]).write(to: symlinkTar)

        let symlinkErr = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(symlinkTar)
        }
        if case .unsafeArchivePath = symlinkErr {
            // Expected
        } else {
            Issue.record("Expected unsafeArchivePath for tar symlink, got \(String(describing: symlinkErr))")
        }

        // 3. tar.gz with hardlink entry (typeflag '1')
        let hardlinkTar = root.appendingPathComponent("hardlink.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/hard.json", typeFlag: UInt8(ascii: "1"), linkName: "repo/cards/data/Cs_Test.json"),
            .init(name: "repo/cards/data/Cs_Test.json", data: goodData),
        ]).write(to: hardlinkTar)

        let hardlinkErr = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(hardlinkTar)
        }
        if case .unsafeArchivePath = hardlinkErr {
            // Expected
        } else {
            Issue.record("Expected unsafeArchivePath for tar hardlink, got \(String(describing: hardlinkErr))")
        }

        // 4. zip with Unix symlink mode (0o120777)
        let symlinkZip = root.appendingPathComponent("symlink.zip")
        try TestFixtures.makeZip([
            .init(name: "repo/cards/data/evil_link", data: Data("/etc/passwd".utf8), unixMode: 0o120777),
        ]).write(to: symlinkZip)

        let zipSymErr = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(symlinkZip)
        }
        if case .unsafeArchivePath = zipSymErr {
            // Expected
        } else {
            Issue.record("Expected unsafeArchivePath for zip symlink, got \(String(describing: zipSymErr))")
        }

        // 5. zip with path traversal
        let traversalZip = root.appendingPathComponent("traversal.zip")
        try TestFixtures.makeZip([
            .init(name: "repo/cards/data/../../../evil.txt", data: Data("evil".utf8)),
        ]).write(to: traversalZip)

        let zipTravErr = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(traversalZip)
        }
        if case .unsafeArchivePath = zipTravErr {
            // Expected
        } else {
            Issue.record("Expected unsafeArchivePath for zip traversal, got \(String(describing: zipTravErr))")
        }

        // Verify original valid install is still 100% intact and no staging dirs remain.
        if case .installed = await manager.verifyInstalledCards() {
            // Intact!
        } else {
            Issue.record("Existing valid cards installation should remain intact after rejected archives")
        }
        let cardsParentContents = try FileManager.default.contentsOfDirectory(
            atPath: paths.cardsDataDirectory.deletingLastPathComponent().path
        )
        #expect(!cardsParentContents.contains(where: { $0.hasPrefix(".staging-") }))
    }

    @Test func `Aborts on SHA-256 mismatch and leaves previous valid installation intact`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsSHA256")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        let goodData = Data("expected-exact-bytes".utf8)
        let tamperedData = Data("tampered-exact-bytes".utf8) // Same length, different SHA-256!
        #expect(goodData.count == tamperedData.count)

        let manifest = CardsManifest(
            upstreamRepo: "The-Steambird/charlotte",
            upstreamCommit: "cccccccccccccccccccccccccccccccccccccccc",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: ["Cs_Test"],
            totalBytes: goodData.count,
            files: [
                .init(path: "Cs_Test.json", size: goodData.count, sha256: AssetManager.sha256Hex(of: goodData)),
            ]
        )

        let manager = try AssetManager(paths: paths, manifest: manifest, minimumFreeSpaceMultiplier: 0)

        let goodArchive = root.appendingPathComponent("good.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/Cs_Test.json", data: goodData),
        ]).write(to: goodArchive)
        _ = try await manager.installCardAssetsFromLocalArchive(goodArchive)

        let tamperedArchive = root.appendingPathComponent("tampered.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/Cs_Test.json", data: tamperedData),
        ]).write(to: tamperedArchive)

        let err = await #expect(throws: AssetManagerError.self) {
            _ = try await manager.installCardAssetsFromLocalArchive(tamperedArchive)
        }
        #expect(err == .checksumMismatch(
            path: "Cs_Test.json",
            expected: AssetManager.sha256Hex(of: goodData),
            actual: AssetManager.sha256Hex(of: tamperedData)
        ))

        // Original good file must remain intact.
        let onDisk = try Data(contentsOf: paths.cardsDataDirectory.appendingPathComponent("Cs_Test.json"))
        #expect(onDisk == goodData)
    }

    @Test func `Per-file delta repair downloads only missing or mismatched files and clearDownloadCache cleans cache`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsDeltaRepair")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        let fileA = Data("alpha-file".utf8)
        let fileB = Data("beta-file".utf8)
        let manifest = CardsManifest(
            upstreamRepo: "The-Steambird/charlotte",
            upstreamCommit: "dddddddddddddddddddddddddddddddddddddddd",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: ["Cs_Test"],
            totalBytes: fileA.count + fileB.count,
            files: [
                .init(path: "a.json", size: fileA.count, sha256: AssetManager.sha256Hex(of: fileA)),
                .init(path: "textures/b.npz", size: fileB.count, sha256: AssetManager.sha256Hex(of: fileB)),
            ]
        )

        // Pre-seed valid a.json and corrupted textures/b.npz on disk.
        try CharlotteFileOps.writeAtomically(fileA, to: paths.cardsDataDirectory.appendingPathComponent("a.json"))
        try CharlotteFileOps.writeAtomically(Data("corrupt!!".utf8), to: paths.cardsDataDirectory.appendingPathComponent("textures/b.npz"))
        try CharlotteFileOps.writeAtomically(Data("temp".utf8), to: paths.downloadsCacheDirectory.appendingPathComponent("partial.tmp"))

        let http = MockHTTPTransport { url in
            if url.absoluteString.hasSuffix("/textures/b.npz") {
                return HTTPResponse(statusCode: 200, data: fileB)
            }
            Issue.record("Should not re-download valid existing file: \(url)")
            return HTTPResponse(statusCode: 404, data: Data())
        }

        let manager = try AssetManager(
            paths: paths,
            manifest: manifest,
            httpTransport: http,
            minimumFreeSpaceMultiplier: 0
        )

        let before = await manager.verifyInstalledCards()
        #expect(before == .corrupted(missingFiles: [], mismatchedFiles: ["textures/b.npz"]))

        let repaired = try await manager.repairOrUpdateCardAssetsPerFile()
        if case .installed(let commit, let cutsceneCount, let count, _) = repaired {
            #expect(commit == manifest.upstreamCommit)
            #expect(cutsceneCount == 1)
            #expect(count == 2)
        } else {
            Issue.record("Expected .installed after repair, got \(repaired)")
        }

        let fetchedURLs = await http.recordedURLs()
        #expect(fetchedURLs.count == 1)
        #expect(fetchedURLs[0].absoluteString.hasSuffix("/textures/b.npz"))

        #expect(await manager.diskUsage(for: .downloadCache) > 0)
        try await manager.clearDownloadCache()
        #expect(await manager.diskUsage(for: .downloadCache) == 0)
    }

    @Test func `Tar extractor guards GNU base-256 overflow, negative PAX size, PAX size alignment, and root dot dir`() throws {
        // Helper building a raw 512-byte tar header with arbitrary size bytes.
        func rawTarHeader(name: String, sizeField: [UInt8], typeFlag: UInt8) -> [UInt8] {
            var h = [UInt8](repeating: 0, count: 512)
            let nb = Array(name.utf8.prefix(100))
            h.replaceSubrange(0..<nb.count, with: nb)
            h.replaceSubrange(124..<(124 + min(12, sizeField.count)), with: sizeField.prefix(12))
            for i in 148..<156 { h[i] = 0x20 }
            h[156] = typeFlag
            let magic = Array("ustar\0".utf8)
            h.replaceSubrange(257..<(257 + magic.count), with: magic)
            h[263] = UInt8(ascii: "0")
            h[264] = UInt8(ascii: "0")
            var sum = 0
            for b in h { sum += Int(b) }
            let cs = Array(String(format: "%06o\0 ", sum).utf8)
            h.replaceSubrange(148..<(148 + cs.count), with: cs)
            return h
        }

        // 1. GNU base-256 Int.max size must throw corruptArchive without arithmetic overflow trap.
        let intMaxBase256: [UInt8] = [0x80, 0x00, 0x00, 0x00, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var overflowTar = Data(rawTarHeader(name: "huge.bin", sizeField: intMaxBase256, typeFlag: UInt8(ascii: "0")))
        overflowTar.append(Data(count: 1024))
        #expect(throws: ArchiveExtractionError.self) {
            _ = try ArchiveExtractor.extractTarEntries(from: overflowTar)
        }

        // 2. Negative PAX size record must throw corruptArchive cleanly.
        let negPAXBody = "11 size=-5\n"
        let negPAXBytes = Data(negPAXBody.utf8)
        var negTar = Data(rawTarHeader(
            name: "pax",
            sizeField: Array(String(format: "%011o\0", negPAXBytes.count).utf8),
            typeFlag: UInt8(ascii: "x")
        ))
        negTar.append(negPAXBytes)
        negTar.append(Data(count: 512 - negPAXBytes.count))
        negTar.append(contentsOf: rawTarHeader(name: "file.txt", sizeField: Array("00000000000\0".utf8), typeFlag: UInt8(ascii: "0")))
        negTar.append(Data(count: 1024))
        #expect(throws: ArchiveExtractionError.self) {
            _ = try ArchiveExtractor.extractTarEntries(from: negTar)
        }

        // 3. Valid PAX size overriding 0-byte header size preserves stream alignment for the next file,
        //    AND standard root "." directory entry (typeFlag '5') is accepted and skipped.
        let firstPayload = Data("hello-pax-world!".utf8)
        let paxBody = "size=\(firstPayload.count)\n"
        var paxRecordLen = paxBody.utf8.count + 2
        while "\(paxRecordLen) \(paxBody)".utf8.count != paxRecordLen {
            paxRecordLen = "\(paxRecordLen) \(paxBody)".utf8.count
        }
        let paxSizeData = Data("\(paxRecordLen) \(paxBody)".utf8)
        let secondPayload = Data("second-file".utf8)

        var validTar = Data()
        validTar.append(contentsOf: rawTarHeader(name: ".", sizeField: Array("00000000000\0".utf8), typeFlag: UInt8(ascii: "5")))
        validTar.append(contentsOf: rawTarHeader(
            name: "pax",
            sizeField: Array(String(format: "%011o\0", paxSizeData.count).utf8),
            typeFlag: UInt8(ascii: "x")
        ))
        validTar.append(paxSizeData)
        validTar.append(Data(count: (512 - (paxSizeData.count % 512)) % 512))
        validTar.append(contentsOf: rawTarHeader(name: "./first.txt", sizeField: Array("00000000000\0".utf8), typeFlag: UInt8(ascii: "0")))
        validTar.append(firstPayload)
        validTar.append(Data(count: (512 - (firstPayload.count % 512)) % 512))
        validTar.append(contentsOf: rawTarHeader(
            name: "./second.txt",
            sizeField: Array(String(format: "%011o\0", secondPayload.count).utf8),
            typeFlag: UInt8(ascii: "0")
        ))
        validTar.append(secondPayload)
        validTar.append(Data(count: (512 - (secondPayload.count % 512)) % 512))
        validTar.append(Data(count: 1024))

        let extracted = try ArchiveExtractor.extractTarEntries(from: validTar)
        #expect(extracted == [
            ArchiveEntry(path: "first.txt", data: firstPayload),
            ArchiveEntry(path: "second.txt", data: secondPayload),
        ])
    }

    @Test func `ZIP extractor rejects Darwin hostOS 19 symlinks, forged entry counts, and stored size mismatch`() throws {
        // 1. Darwin (hostOS == 19) symlink must be rejected.
        var darwinZip = Array(TestFixtures.makeZip([
            .init(name: "link", data: Data("/etc/passwd".utf8), unixMode: 0o120777),
        ]))
        // Patch versionMadeBy high byte from 3 (Unix) to 19 (macOS/Darwin) in Central Directory.
        for i in 0..<(darwinZip.count - 6) {
            if darwinZip[i] == 0x50, darwinZip[i + 1] == 0x4B, darwinZip[i + 2] == 0x01, darwinZip[i + 3] == 0x02 {
                darwinZip[i + 5] = 19
            }
        }
        let symErr = #expect(throws: ArchiveExtractionError.self) {
            _ = try ArchiveExtractor.extractZipEntries(from: Data(darwinZip))
        }
        #expect(symErr == .forbiddenLinkEntry("link"))

        // 2. Forged EOCD entry count > cdSize / 46 must fail before reserveCapacity.
        var forgedCountZip = Array(TestFixtures.makeZip([
            .init(name: "ok.txt", data: Data("ok".utf8)),
        ]))
        let eocdStart = forgedCountZip.count - 22
        forgedCountZip[eocdStart + 10] = 0xFF
        forgedCountZip[eocdStart + 11] = 0xFF // 65535 entries in tiny CD
        #expect(throws: ArchiveExtractionError.self) {
            _ = try ArchiveExtractor.extractZipEntries(from: Data(forgedCountZip))
        }

        // 3. Stored (method 0) entry with compressedSize != uncompressedSize must fail before slice allocation.
        var mismatchZip = Array(TestFixtures.makeZip([
            .init(name: "a.txt", data: Data("12345".utf8)),
        ]))
        for i in 0..<(mismatchZip.count - 28) {
            if mismatchZip[i] == 0x50, mismatchZip[i + 1] == 0x4B, mismatchZip[i + 2] == 0x01, mismatchZip[i + 3] == 0x02 {
                // Set compressedSize = 100 while uncompressedSize remains 5.
                mismatchZip[i + 20] = 100
                mismatchZip[i + 21] = 0
                mismatchZip[i + 22] = 0
                mismatchZip[i + 23] = 0
            }
        }
        #expect(throws: ArchiveExtractionError.self) {
            _ = try ArchiveExtractor.extractZipEntries(from: Data(mismatchZip))
        }
    }

    @Test func `installCardAssetsStream emits terminal state exactly once and normalizes uppercase manifest hashes`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsStreamOnce")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        struct FailingTransport: AssetDownloadTransport {
            let error: any Error
            func downloadArchive(
                from url: URL,
                destinationURL: URL,
                resumeDataURL: URL,
                onProgress: @escaping @Sendable (Int64, Int64?) -> Void
            ) async throws -> URL {
                throw error
            }
        }

        let payload = Data("uppercase-sha-check".utf8)
        let upperManifest = CardsManifest(
            upstreamRepo: "The-Steambird/charlotte",
            upstreamCommit: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: ["Cs_Test"],
            totalBytes: payload.count,
            files: [
                .init(path: "Cs_Test.json", size: payload.count, sha256: AssetManager.sha256Hex(of: payload).uppercased()),
            ]
        )

        // 1. Failing stream must yield `.failed` strictly ONCE.
        let failManager = try AssetManager(
            paths: paths,
            manifest: upperManifest,
            downloadTransport: FailingTransport(error: AssetManagerError.downloadFailed("offline")),
            minimumFreeSpaceMultiplier: 0
        )
        var failEvents: [AssetTransferState] = []
        for await event in failManager.installCardAssetsStream() {
            failEvents.append(event)
        }
        let failedCount = failEvents.filter {
            if case .failed = $0 { return true }
            return false
        }.count
        #expect(failedCount == 1)

        // 2. Cancelled stream must yield `.cancelled` strictly ONCE.
        let cancelManager = try AssetManager(
            paths: paths,
            manifest: upperManifest,
            downloadTransport: FailingTransport(error: CancellationError()),
            minimumFreeSpaceMultiplier: 0
        )
        var cancelEvents: [AssetTransferState] = []
        for await event in cancelManager.installCardAssetsStream() {
            cancelEvents.append(event)
        }
        #expect(cancelEvents.filter { $0 == .cancelled }.count == 1)

        // 3. Uppercase SHA-256 in manifest passes install and verifyInstalledCards().
        let archiveFile = root.appendingPathComponent("upper.tar.gz")
        try TestFixtures.makeTarGz([
            .init(name: "repo/cards/data/Cs_Test.json", data: payload),
        ]).write(to: archiveFile)
        _ = try await failManager.installCardAssetsFromLocalArchive(archiveFile)
        if case .installed = await failManager.verifyInstalledCards() {
            // Expected
        } else {
            Issue.record("Expected uppercase manifest SHA-256 to verify cleanly")
        }

        // 4. Pre-cancelled task on URLSessionAssetDownloadTransport fails immediately without hanging.
        let transport = URLSessionAssetDownloadTransport()
        let task = Task {
            try await transport.downloadArchive(
                from: URL(string: "https://example.invalid/cards.tar.gz")!,
                destinationURL: root.appendingPathComponent("out.tar.gz"),
                resumeDataURL: root.appendingPathComponent("out.resume"),
                onProgress: { _, _ in }
            )
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test func `installCardAssets removes downloaded archive from cache and reports cutsceneCount and fileCount`() async throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "AssetsArchiveCleanup")
        defer { TestFixtures.removeTempDirectory(root) }
        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        // Verify bundled manifest cutscene count helper before any download.
        #expect(AssetManager.manifestSupportedCutsceneCount == 8)
        let bundledManager = try AssetManager(paths: paths, minimumFreeSpaceMultiplier: 0)
        #expect(bundledManager.manifestSupportedCutsceneCount == 8)

        // Build a synthetic 8-cutscene, 183-file manifest matching bundled counts.
        let bundled = try CardsManifest.loadBundled()
        var entries: [CardsManifest.FileEntry] = []
        var tarInputs: [TestFixtures.TarMemberSpec] = []
        var totalBytes = 0
        for (idx, fileEntry) in bundled.files.enumerated() {
            let payload = Data("file-\(idx)".utf8)
            totalBytes += payload.count
            entries.append(.init(
                path: fileEntry.path,
                size: payload.count,
                sha256: AssetManager.sha256Hex(of: payload)
            ))
            tarInputs.append(.init(name: "charlotte-test/cards/data/\(fileEntry.path)", data: payload))
        }
        let manifest = CardsManifest(
            upstreamRepo: bundled.upstreamRepo,
            upstreamCommit: "1111111111111111111111111111111111111111",
            archiveURL: "https://example.invalid/cards.tar.gz",
            rawBaseURL: "https://example.invalid/raw/cards/data",
            supportedStems: bundled.supportedStems,
            totalBytes: totalBytes,
            files: entries
        )
        let archiveData = try TestFixtures.makeTarGz(tarInputs)

        struct LocalWritingTransport: AssetDownloadTransport {
            let archiveBytes: Data
            func downloadArchive(
                from url: URL,
                destinationURL: URL,
                resumeDataURL: URL,
                onProgress: @escaping @Sendable (Int64, Int64?) -> Void
            ) async throws -> URL {
                try FileManager.default.createDirectory(
                    at: destinationURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try archiveBytes.write(to: destinationURL)
                try Data("stale-resume".utf8).write(to: resumeDataURL)
                onProgress(Int64(archiveBytes.count), Int64(archiveBytes.count))
                return destinationURL
            }
        }

        let manager = try AssetManager(
            paths: paths,
            manifest: manifest,
            downloadTransport: LocalWritingTransport(archiveBytes: archiveData),
            minimumFreeSpaceMultiplier: 0
        )

        let installedStatus = try await manager.installCardAssets()
        if case .installed(let commit, let cutsceneCount, let fileCount, let diskBytes) = installedStatus {
            #expect(commit == manifest.upstreamCommit)
            #expect(cutsceneCount == 8)
            #expect(fileCount == 183)
            #expect(diskBytes >= Int64(totalBytes))
        } else {
            Issue.record("Expected .installed status, got \(installedStatus)")
        }

        // Downloaded archive and resume file MUST be removed automatically after install.
        let expectedCachedArchive = paths.downloadsCacheDirectory
            .appendingPathComponent("cards-\(manifest.upstreamCommit.prefix(12)).tar.gz")
        #expect(!FileManager.default.fileExists(atPath: expectedCachedArchive.path))
        #expect(await manager.diskUsage(for: .downloadCache) == 0)

        // When a newer manifest commit is loaded, verifyInstalledCards reports .needsUpdate with counts & diskBytes.
        let newerManifest = CardsManifest(
            upstreamRepo: manifest.upstreamRepo,
            upstreamCommit: "2222222222222222222222222222222222222222",
            archiveURL: manifest.archiveURL,
            rawBaseURL: manifest.rawBaseURL,
            supportedStems: manifest.supportedStems,
            totalBytes: manifest.totalBytes,
            files: manifest.files
        )
        let newerManager = try AssetManager(paths: paths, manifest: newerManifest, minimumFreeSpaceMultiplier: 0)
        let updateStatus = await newerManager.verifyInstalledCards()
        if case .needsUpdate(let installedCommit, let expectedCommit, let cutsceneCount, let fileCount, let diskBytes) = updateStatus {
            #expect(installedCommit == manifest.upstreamCommit)
            #expect(expectedCommit == newerManifest.upstreamCommit)
            #expect(cutsceneCount == 8)
            #expect(fileCount == 183)
            #expect(diskBytes >= Int64(totalBytes))
            #expect(updateStatus.cutsceneCount == 8)
            #expect(updateStatus.fileCount == 183)
            #expect(updateStatus.diskUsageBytes == diskBytes)
        } else {
            Issue.record("Expected .needsUpdate status, got \(updateStatus)")
        }
    }
}
