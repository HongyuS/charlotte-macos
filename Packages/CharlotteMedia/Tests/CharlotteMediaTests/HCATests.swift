// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Testing

@Suite("HCA Audio Decryptor and CRC-16")
struct HCATests {
    private static let sampleKey = DecryptionKey(combined: 0x77665544332211)

    // MARK: - Cipher Table

    @Test
    func `Cipher 0x38 table matches two-word reference across random and boundary keys`() {
        var rng = SeededRNG(seed: 0)
        var pairs: [([UInt8], [UInt8])] = (0..<10).map { _ in
            (rng.nextBytes(count: 4), rng.nextBytes(count: 4))
        }
        // Borrow from key2 when key1 == 0
        pairs.append(([0, 0, 0, 0], [0x55, 0x66, 0x77, 0]))
        // Wrapped zero key (1 << 56)
        pairs.append(([0, 0, 0, 0], [0, 0, 0, 1]))
        // Exact zero key
        pairs.append(([0, 0, 0, 0], [0, 0, 0, 0]))

        for (key1, key2) in pairs {
            var combined: UInt64 = 0
            for i in 0..<4 { combined |= UInt64(key1[i]) << (i * 8) }
            for i in 0..<4 { combined |= UInt64(key2[i]) << ((i + 4) * 8) }

            #expect(HCACipher.buildTable(for: combined) == hcaCipherTableReference(key1: key1, key2: key2))
        }
    }

    // MARK: - CRC-16

    @Test
    func `CRC-16 check value for 123456789 is 0xFEE8`() {
        #expect(HCACRC16.checksum(Data("123456789".utf8)) == 0xFEE8)
    }

    // MARK: - Header Parsing & Validation

    @Test
    func `Header fields are parsed and body is bounded by declared blocks`() throws {
        let extraTrailer = Data(repeating: 0xEE, count: 19)
        let blob = makeHCA(cipherType: 0x38, blockSize: 0x40, blockCount: 3) + extraTrailer
        let hca = try HCAFile(data: blob)

        #expect(hca.blockCount == 3)
        #expect(hca.blockSize == 0x40)
        #expect(hca.channelCount == 2)
        #expect(hca.sampleRate == 48_000)
        #expect(hca.cipherType == 0x38)
        #expect(hca.data.count == 0x40 * 3)
    }

    @Test
    func `High-bit obfuscated chunk tags and all optional chunks are parsed and de-obfuscated`() throws {
        let blob = makeHCA(
            cipherType: 0x38,
            blockSize: 0x20,
            blockCount: 2,
            obfuscateTags: true,
            useDecChunk: true,
            includeOptionalChunks: true
        )
        let hca = try HCAFile(data: blob)

        #expect(Array(hca.header[0..<4]) == Array("HCA\0".utf8))
        #expect(Array(hca.header[8..<12]) == Array("fmt\0".utf8))
        #expect(Array(hca.header[24..<28]) == Array("dec\0".utf8))
        #expect(hca.cipherType == 0x38)

        let storedCRC = (UInt16(hca.header[hca.header.count - 2]) << 8) | UInt16(hca.header[hca.header.count - 1])
        #expect(storedCRC == HCACRC16.checksum(hca.header[..<(hca.header.count - 2)]))
    }

    @Test
    func `Header chunks overlapping the trailing 2-byte CRC slot throw corruptHeader`() throws {
        // Minimal valid HCA header with HCA(8) + fmt(16) + comp(16) + ciph(6) = 46 bytes + 2 CRC = 48 bytes.
        let valid = makeHCA(cipherType: 0x38, blockSize: 0x20, blockCount: 1)
        let parsed = try HCAFile(data: valid)
        #expect(parsed.header.count == 48)
        #expect(parsed.cipherType == 0x38)

        // dataOffset = 46 leaves 0 bytes for CRC-16, overlapping ciph's cipherType bytes.
        var overlap0 = valid
        overlap0[6] = 0
        overlap0[7] = 46
        #expect(throws: HCAError.corruptHeader) {
            _ = try HCAFile(data: overlap0)
        }

        // dataOffset = 47 leaves only 1 byte for CRC-16, overlapping ciph's second byte.
        var overlap1 = valid
        overlap1[6] = 0
        overlap1[7] = 47
        #expect(throws: HCAError.corruptHeader) {
            _ = try HCAFile(data: overlap1)
        }
    }

    @Test
    func `Truncated header throws corruptHeader`() {
        let truncated = makeHCA().prefix(12)
        #expect(throws: HCAError.corruptHeader) {
            _ = try HCAFile(data: Data(truncated))
        }
    }

    @Test
    func `Zero block size throws zeroBlockSize`() {
        let blob = makeHCA(blockSize: 0, blockCount: 0)
        #expect(throws: HCAError.zeroBlockSize) {
            _ = try HCAFile(data: blob)
        }
    }

    @Test
    func `Missing fmt or comp chunks throw specific HCAError cases`() {
        var missingFmt = makeHCA()
        missingFmt.replaceSubrange(8..<12, with: Data("XXXX".utf8))
        #expect(throws: HCAError.missingFmtChunk) {
            _ = try HCAFile(data: missingFmt)
        }

        var missingComp = makeHCA()
        missingComp.replaceSubrange(24..<28, with: Data("XXXX".utf8))
        #expect(throws: HCAError.missingCompChunk) {
            _ = try HCAFile(data: missingComp)
        }
    }

    @Test
    func `Unsupported cipher type throws invalidCipherType`() {
        let blob = makeHCA(cipherType: 1)
        #expect(throws: HCAError.invalidCipherType(1)) {
            _ = try HCAFile(data: blob)
        }
    }

    // MARK: - Decryption & Per-Block CRC Save

    @Test
    func `Decrypt translates cipher 0x38 body, clears ciph type, and save writes block CRCs`() throws {
        try withTemporaryDirectory { dir in
            let pattern = (0..<4).flatMap { _ in Array(UInt8(0)..<UInt8(0x20)) }
            let original = makeHCA(cipherType: 0x38, blockSize: 0x20, blockCount: 4, body: Data(pattern))
            let url = dir.appendingPathComponent("Cs_Test_0.hca")
            try original.write(to: url)

            var hca = try HCAFile(contentsOf: url)
            hca.decrypt(key: Self.sampleKey)
            #expect(hca.cipherType == 0)
            #expect(hca.data != pattern)

            try hca.save(to: url)
            let written = try Data(contentsOf: url)
            #expect(written == hca.serializedData())

            let reloaded = try HCAFile(contentsOf: url)
            #expect(reloaded.cipherType == 0)

            let body = written.dropFirst(hca.header.count)
            #expect(body.count == 4 * 0x20)
            for blockIndex in 0..<4 {
                let start = body.startIndex + blockIndex * 0x20
                let block = Array(body[start..<(start + 0x20)])
                let storedCRC = (UInt16(block[0x1E]) << 8) | UInt16(block[0x1F])
                #expect(storedCRC == HCACRC16.checksum(block[..<0x1E]))
            }
        }
    }

    @Test
    func `Decrypt on unencrypted cipher type 0 leaves data unchanged`() throws {
        let body = Data(0..<0x40)
        var hca = try HCAFile(data: makeHCA(cipherType: 0, blockSize: 0x20, blockCount: 2, body: body))
        hca.decrypt(key: Self.sampleKey)
        #expect(hca.data == Array(body))
        #expect(hca.cipherType == 0)
    }
}
