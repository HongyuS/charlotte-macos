// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import CommonCrypto
import Foundation
import Testing

@Suite("USM Parser, @UTF Reader, and Decryptor")
struct USMTests {
    private static let threshold = USMFormat.maskStart + USMFormat.minMaskedLength

    // MARK: - Pre-7.1 XOR Decryption

    @Test(
        "Pre-7.1 XOR decryption matches byte-by-byte reference chain across sizes and tail parities",
        arguments: [
            threshold,
            threshold + 1,
            threshold + 0x1F,
            threshold + 0x20,
            threshold + 0x21,
            0x4321,
        ]
    )
    func decryptLegacyVideoMatchesReferenceChain(size: Int) {
        var rng = SeededRNG(seed: UInt64(size))
        let payload = rng.nextBytes(count: size)
        let cipher = USMVideoCipher(combinedKey: 0x77665544332211)

        var fast = payload
        var reference = payload
        cipher.decryptLegacyVideo(&fast)
        maskVideoReference(cipher: cipher, data: &reference)

        #expect(fast != payload)
        #expect(fast == reference)
    }

    @Test
    func `Pre-7.1 XOR decryption leaves payloads below threshold untouched`() {
        let payload = [UInt8](repeating: 0x5A, count: Self.threshold - 1)
        let cipher = USMVideoCipher(combinedKey: 0x07060504030201)
        var output = payload
        cipher.decryptLegacyVideo(&output)
        #expect(output == payload)
    }

    // MARK: - v7.1+ AES-128-CTR Decryption

    @Test
    func `v7.1+ stream decryption matches AES-ECB counter blocks`() throws {
        let key = Data(0..<16)
        var data = [UInt8](repeating: 0, count: USMFormat.maskStart + 0x27)
        try USMVideoCipher.decryptStream(
            &data,
            aesKey: key,
            nonce: 0x0102030405060708,
            frameTime: 0x0A0B0C0D
        )

        func aesECBBlock(_ block: [UInt8]) throws -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 16)
            var moved = 0
            let status = key.withUnsafeBytes { keyPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    block,
                    16,
                    &out,
                    16,
                    &moved
                )
            }
            try #require(status == kCCSuccess && moved == 16)
            return out
        }

        let iv0: [UInt8] = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x0A, 0x0B, 0x0C, 0x0D, 0x00, 0x00, 0x00, 0x00,
        ]
        var iv1 = iv0; iv1[15] = 1
        var iv2 = iv0; iv2[15] = 2

        let expectedStream = try aesECBBlock(iv0) + aesECBBlock(iv1) + Array(aesECBBlock(iv2).prefix(7))
        #expect(Array(data[..<USMFormat.maskStart]) == [UInt8](repeating: 0, count: USMFormat.maskStart))
        #expect(Array(data[USMFormat.maskStart...]) == expectedStream)
    }

    @Test
    func `v7.1+ stream decryption rejects non-16-byte AES keys`() {
        var buffer = [UInt8](repeating: 0, count: USMFormat.maskStart + 32)
        #expect(throws: USMError.invalidAESKeyLength(8)) {
            try USMVideoCipher.decryptStream(&buffer, aesKey: Data(repeating: 1, count: 8), nonce: 1, frameTime: 0)
        }
    }

    // MARK: - @UTF Table & Video Nonce

    @Test(
        "videoNonce reads optional nonce column from leading @SFV header",
        arguments: [
            (UInt64?(0x3CEFE9EAB8C72E7A), UInt64?(0x3CEFE9EAB8C72E7A)),
            (UInt64?(0), UInt64?(0)),
            (nil, nil),
        ]
    )
    func videoNonceFromLeadingHeader(inputNonce: UInt64?, expected: UInt64?) throws {
        let usm = makeVideoHeaderChunk(nonce: inputNonce) + makeUSMChunk(signature: "@SFV", payload: Data("video".utf8))
        #expect(try UTFTableReader.videoNonce(in: usm) == expected)
    }

    @Test
    func `UTFTableReader decodes all supported types and storage classes`() throws {
        var constU16 = Data(); constU16.appendUInt16BE(0x1234)
        var rowU64 = Data(); rowU64.appendUInt64BE(0x1122334455667788)
        var rowF32 = Data(); rowF32.appendUInt32BE(Float(3.5).bitPattern)
        let rowStr = Data([0x00, 0x00, 0x00, 0x0E])
        let rowBlob = Data([1, 2, 3, 4, 5, 6, 7, 8])

        let payload = makeUTFTable(columns: [
            ("zero_col", 0x14, Data(), Data()),
            ("const_u16", 0x32, constU16, Data()),
            ("row_u64", 0x56, Data(), rowU64),
            ("row_f32", 0x58, Data(), rowF32),
            ("row_str", 0x5A, Data(), rowStr),
            ("row_blob", 0x5B, Data(), rowBlob),
        ])
        let row = try UTFTableReader.readFirstRow(from: payload)
        #expect(row["zero_col"] == .zero)
        #expect(row["zero_col"]?.uint64Value == 0)
        #expect(row["const_u16"] == .uint16(0x1234))
        #expect(row["row_u64"] == .uint64(0x1122334455667788))
        #expect(row["row_f32"] == .float(3.5))
        #expect(row["row_str"] == .stringOffset(rowStr))
        #expect(row["row_blob"] == .dataBlob(rowBlob))
    }

    @Test
    func `Corrupt @UTF video header, inflated columnCount, and non-uint64 nonce throw corruptVideoHeader`() {
        let badHeader = makeUSMChunk(signature: "@SFV", payload: Data("NOT_UTF!".utf8), dataType: 1)
        #expect(throws: USMError.corruptVideoHeader) {
            _ = try UTFTableReader.videoNonce(in: badHeader)
        }

        // 24-byte table claiming 65,535 columns must be rejected before allocation.
        var inflatedTable = Data(repeating: 0, count: 24)
        inflatedTable[16] = 0xFF
        inflatedTable[17] = 0xFF
        var inflatedPayload = Data("@UTF".utf8)
        inflatedPayload.appendUInt32BE(24)
        inflatedPayload.append(inflatedTable)
        #expect(throws: USMError.corruptVideoHeader) {
            _ = try UTFTableReader.readFirstRow(from: inflatedPayload)
        }

        // A "nonce" column with a non-uint64 type (float or negative int64) must throw rather than return nil.
        var floatBytes = Data(); floatBytes.appendUInt32BE(Float(1.5).bitPattern)
        let floatNonce = makeUSMChunk(
            signature: "@SFV",
            payload: makeUTFTable(columns: [("nonce", 0x58, Data(), floatBytes)]),
            dataType: 1
        )
        #expect(throws: USMError.corruptVideoHeader) {
            _ = try UTFTableReader.videoNonce(in: floatNonce)
        }

        var negBytes = Data(); negBytes.appendUInt64BE(UInt64(bitPattern: Int64(-1)))
        let negNonce = makeUSMChunk(
            signature: "@SFV",
            payload: makeUTFTable(columns: [("nonce", 0x57, Data(), negBytes)]),
            dataType: 1
        )
        #expect(throws: USMError.corruptVideoHeader) {
            _ = try UTFTableReader.videoNonce(in: negNonce)
        }
    }

    // MARK: - Demuxing & Error Guards

    @Test
    func `Demux extracts video and multi-channel audio streams`() throws {
        try withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Test.usm")
            let outDir = dir.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

            let raw = makeUSMChunk(signature: "@SFV", payload: Data("video".utf8))
                + makeUSMChunk(signature: "@SFA", payload: Data("audio0".utf8), channel: 0)
                + makeUSMChunk(signature: "@SFA", payload: Data("audio1".utf8), channel: 1)
            try raw.write(to: usmURL)

            var notifiedCreated: [String] = []
            let demuxer = USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 0), nonce: nil)
            let result = try demuxer.demux(to: outDir, onFileCreated: { url in
                notifiedCreated.append(url.lastPathComponent)
            })

            #expect(result.videoURL == outDir.appendingPathComponent("Cs_Test.ivf"))
            #expect(try Data(contentsOf: result.videoURL) == Data("video".utf8))
            #expect(try Data(contentsOf: outDir.appendingPathComponent("Cs_Test_0.hca")) == Data("audio0".utf8))
            #expect(try Data(contentsOf: outDir.appendingPathComponent("Cs_Test_1.hca")) == Data("audio1".utf8))
            #expect(result.audioURLs.map(\.lastPathComponent) == ["Cs_Test_0.hca", "Cs_Test_1.hca"])
            #expect(result.createdFiles.map(\.lastPathComponent) == ["Cs_Test.ivf", "Cs_Test_0.hca", "Cs_Test_1.hca"])
            #expect(notifiedCreated == ["Cs_Test.ivf", "Cs_Test_0.hca", "Cs_Test_1.hca"])
        }
    }

    @Test
    func `Demux skips non-data metadata chunks`() throws {
        try withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Test.usm")
            let raw = makeUSMChunk(signature: "@SFV", payload: Data("meta".utf8), dataType: 1)
                + makeUSMChunk(signature: "@SFV", payload: Data("video".utf8), dataType: 0)
            try raw.write(to: usmURL)

            let result = try USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 0), nonce: nil)
                .demux(to: dir)
            #expect(try Data(contentsOf: result.videoURL) == Data("video".utf8))
        }
    }

    @Test
    func `Demux warns once per distinct unknown signature and ignores known control chunks`() throws {
        try withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Test.usm")
            let raw = makeUSMChunk(signature: "CRID", payload: Data("header".utf8))
                + makeUSMChunk(signature: "@CUE", payload: Data("cue".utf8))
                + makeUSMChunk(signature: "@ALP", payload: Data("alpha".utf8))
                + makeUSMChunk(signature: "@XXX", payload: Data("a".utf8))
                + makeUSMChunk(signature: "@XXX", payload: Data("b".utf8))
                + makeUSMChunk(signature: "@SFV", payload: Data("video".utf8))
            try raw.write(to: usmURL)

            var warned: [Data] = []
            let result = try USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 0), nonce: nil)
                .demux(to: dir, onUnknownSignature: { warned.append($0) })

            #expect(warned == [Data("@XXX".utf8)])
            #expect(result.unknownSignatures == [Data("@XXX".utf8)])
            #expect(result.audioURLs.isEmpty)
            #expect(result.createdFiles.map(\.lastPathComponent) == ["Cs_Test.ivf"])
        }
    }

    @Test
    func `Demux decrypts v7.1+ AES-CTR video chunks and rejects missing AES key`() throws {
        try withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Stream.usm")
            let aesKey = Data(0..<16)
            let nonce: UInt64 = 0x1122334455667788
            let plaintext = Data(0..<128)

            var encrypted = Array(plaintext)
            try USMVideoCipher.decryptStream(&encrypted, aesKey: aesKey, nonce: nonce, frameTime: 7)

            let raw = makeVideoHeaderChunk(nonce: nonce)
                + makeUSMChunk(signature: "@SFV", payload: Data(encrypted), frameTime: 7)
            try raw.write(to: usmURL)

            #expect(throws: USMError.missingAESKey) {
                _ = try USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 5), nonce: nonce)
                    .demux(to: dir)
            }

            let key = DecryptionKey(combined: 5, aesKey: aesKey)
            let result = try USMDemuxer(fileURL: usmURL, key: key, nonce: nonce).demux(to: dir)
            #expect(try Data(contentsOf: result.videoURL) == plaintext)
        }
    }

    @Test(
        "Corrupt or truncated USM chunks are rejected",
        arguments: [
            (makeBareUSMHeader(dataSize: 4, dataOffset: 0x18), USMError.corruptChunk(offset: 0)),
            (makeBareUSMHeader(dataSize: 0, dataOffset: 0), USMError.corruptChunk(offset: 0)),
            (
                makeUSMChunk(signature: "@SFV", payload: Data("video".utf8))
                    + makeUSMChunk(signature: "@SFA", payload: Data("audio".utf8)).dropLast(2),
                USMError.truncatedChunk(offset: 37)
            ),
            (makeBareUSMHeader(dataSize: 0xFFFF_FFFF, dataOffset: 0x18), USMError.truncatedChunk(offset: 0)),
        ]
    )
    func brokenChunkRejected(rawBytes: Data, expectedError: USMError) throws {
        try withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Bad.usm")
            try rawBytes.write(to: usmURL)
            let demuxer = USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 0), nonce: nil)
            #expect(throws: expectedError) {
                _ = try demuxer.demux(to: dir)
            }
        }
    }

    @Test
    func `Chunk reader handles non-default dataOffset and paddingSize`() throws {
        let first = makeUSMChunk(
            signature: "@SFV",
            payload: Data("frame0".utf8),
            dataOffset: 0x20,
            paddingSize: 12
        )
        let second = makeUSMChunk(
            signature: "@SFA",
            payload: Data("audio0".utf8),
            channel: 2,
            dataOffset: 0x18,
            paddingSize: 4
        )
        let reader = USMChunkReader(data: first + second)
        var payloads: [(Data, Data)] = []
        try reader.forEachChunk { slice, payload in
            payloads.append((slice.header.signature, Data(payload)))
            return true
        }
        #expect(payloads.count == 2)
        #expect(payloads[0].0 == USMFormat.signatureSFV)
        #expect(payloads[0].1 == Data("frame0".utf8))
        #expect(payloads[1].0 == USMFormat.signatureSFA)
        #expect(payloads[1].1 == Data("audio0".utf8))
    }

    @Test
    func `Demux respects Swift Task cancellation before creating files on small inputs`() async throws {
        try await withTemporaryDirectory { dir in
            let usmURL = dir.appendingPathComponent("Cs_Cancel.usm")
            let outDir = dir.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

            let raw = makeUSMChunk(signature: "@SFV", payload: Data("video".utf8))
                + makeUSMChunk(signature: "@SFA", payload: Data("audio".utf8))
            try raw.write(to: usmURL)

            let task = Task<Void, Error> {
                withUnsafeCurrentTask { $0?.cancel() }
                let demuxer = USMDemuxer(fileURL: usmURL, key: DecryptionKey(combined: 0), nonce: nil)
                _ = try demuxer.demux(to: outDir)
            }

            await #expect(throws: CancellationError.self) {
                try await task.value
            }

            let created = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            #expect(created.isEmpty)
        }
    }
}
