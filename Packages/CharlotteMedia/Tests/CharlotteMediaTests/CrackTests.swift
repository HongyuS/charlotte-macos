// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Testing

@Suite("Offline Pre-7.1 56-Bit Key Cracker")
struct CrackTests {
    private static let testKey: UInt64 = 0x77665544332211

    private static func makeVP9LikePlaintext(rng: inout SeededRNG, blocks: Int) -> [UInt8] {
        var data = rng.nextBytes(count: blocks * USMFormat.blockSize)
        for _ in 0..<(data.count / 40) {
            let i = Int(rng.next() % UInt64(data.count - 1))
            let pairByte: UInt8 = rng.nextUnitDouble() < 0.7 ? 0x00 : 0xFF
            data[i] = pairByte
            data[i + 1] = pairByte
        }
        return data
    }

    private static func makeEncryptedVideoChunk(rng: inout SeededRNG, key: UInt64) -> Data {
        var payload = encryptLegacyUSMBody(plaintext: makeVP9LikePlaintext(rng: &rng, blocks: 900), key: key)
        payload.replaceSubrange(0..<4, with: Data("DKIF".utf8))
        return makeUSMChunk(signature: "@SFV", payload: payload)
    }

    @Test
    func `Stage schedule covers every mask byte and adjacent pair exactly once`() {
        let entries = USMKeyCracker.stages.flatMap(\.entries).sorted()
        let pairs = USMKeyCracker.stages.flatMap(\.pairs).sorted()

        #expect(entries == Array(0..<USMFormat.blockSize))
        #expect(pairs == Array(0..<(USMFormat.blockSize - 1)))
    }

    @Test
    func `Stage expansions reproduce USMVideoCipher.buildMask across random keys`() {
        var rng = SeededRNG(seed: 101)
        for _ in 0..<12 {
            let key = rng.nextKey56()
            let truth = USMVideoCipher.buildMask(for: key)

            var mask = [UInt8](repeating: 0, count: USMFormat.blockSize)
            for stage in USMKeyCracker.stages {
                let seed: Int
                switch stage.id {
                case .bytes1And2: seed = (Int(truth[0x01]) << 8) | Int(truth[0x02])
                case .byte0: seed = Int(truth[0x00])
                case .byte3: seed = Int(truth[0x03])
                case .byte4: seed = Int(truth[0x04])
                case .byte6: seed = Int(truth[0x06])
                case .byte5: seed = Int(truth[0x05])
                }
                USMKeyCracker.expand(stage: stage.id, mask: &mask, value: seed)
            }

            #expect(mask == truth)
        }
    }

    @Test
    func `keyFromMask inverts USMVideoCipher.buildMask across random keys`() {
        var rng = SeededRNG(seed: 202)
        for _ in 0..<12 {
            let key = rng.nextKey56()
            let mask = USMVideoCipher.buildMask(for: key)
            #expect(USMKeyCracker.keyFromMask(mask) == DecryptionKey(combined: key))
        }
    }

    @Test
    func `crackKey recovers exact 56-bit key from synthetic pre-7.1 USM`() throws {
        try withTemporaryDirectory { dir in
            var rng = SeededRNG(seed: 3)
            var bytes = makeVideoHeaderChunk(nonce: nil)
            for _ in 0..<8 {
                bytes.append(Self.makeEncryptedVideoChunk(rng: &rng, key: Self.testKey))
            }
            let url = dir.appendingPathComponent("Cs_Test.usm")
            try bytes.write(to: url)

            let result = try USMKeyCracker.crackKey(at: url)
            #expect(result == .recovered(key: DecryptionKey(combined: Self.testKey), analyzedBlocks: 8 * 900))
        }
    }

    @Test
    func `crackKey declines v7.1+ stream-cipher files`() throws {
        let bytes = makeVideoHeaderChunk(nonce: 1) + makeUSMChunk(signature: "@SFV", payload: Data("DKIF".utf8))
        let result = try USMKeyCracker.crackKey(in: USMChunkReader(data: bytes))
        #expect(result == .declined(.streamCipherNotCrackable))
    }

    @Test
    func `crackKey declines files with too little encrypted video`() throws {
        let payload = Data("DKIF".utf8) + Data(count: USMFormat.maskStart + USMFormat.minMaskedLength)
        var bytes = makeVideoHeaderChunk(nonce: nil)
        for _ in 0..<4 {
            bytes.append(makeUSMChunk(signature: "@SFV", payload: payload))
        }
        let result = try USMKeyCracker.crackKey(in: USMChunkReader(data: bytes))
        guard case .declined(.insufficientEncryptedVideo(let used)) = result else {
            Issue.record("Expected insufficientEncryptedVideo decline, got \(result)")
            return
        }
        #expect(used < USMKeyCracker.minSampleBytes)
    }

    @Test
    func `Repeated payloads are dealt once and single-payload files are declined`() throws {
        let smallPayload = Data("DKIF".utf8) + Data(count: USMFormat.cipherStart + 100 * USMFormat.blockSize - 4)
        var smallBytes = Data()
        for _ in 0..<5 {
            smallBytes.append(makeUSMChunk(signature: "@SFV", payload: smallPayload))
        }
        let sample = try USMKeyCracker.collect(from: USMChunkReader(data: smallBytes))
        #expect(sample.usedBytes == 100 * USMFormat.blockSize)
        #expect(sample.left.blocks == 100)
        #expect(sample.right.blocks == 0)

        let largePayload = Data("DKIF".utf8) + Data(count: USMFormat.cipherStart + 3200 * USMFormat.blockSize - 4)
        var largeBytes = makeVideoHeaderChunk(nonce: nil)
        for _ in 0..<4 {
            largeBytes.append(makeUSMChunk(signature: "@SFV", payload: largePayload))
        }
        let result = try USMKeyCracker.crackKey(in: USMChunkReader(data: largeBytes))
        #expect(result == .declined(.singleDistinctPayload))
    }

    @Test
    func `Split-half verification rejects pure uniform noise`() {
        var rng = SeededRNG(seed: 11)
        var left = USMKeyCracker.HalfStatistics()
        var right = USMKeyCracker.HalfStatistics()

        for i in 0..<30 {
            let body = Data(count: USMFormat.cipherStart) + Data(rng.nextBytes(count: USMFormat.blockSize * 60))
            if i % 2 == 0 {
                left.add(payload: body)
            } else {
                right.add(payload: body)
            }
        }

        let used = (left.blocks + right.blocks) * USMFormat.blockSize
        let sample = USMKeyCracker.Sample(left: left, right: right, hasIVFHeader: true, usedBytes: used)
        #expect(USMKeyCracker.evaluate(sample) == .failure(.halvesDisagreed(sampledBytes: used)))
    }

    @Test
    func `USMFormat.isMasked agrees with USMVideoCipher.decryptLegacyVideo around threshold`() {
        let cipher = USMVideoCipher(combinedKey: 0x07060504030201)
        let threshold = USMFormat.maskStart + USMFormat.minMaskedLength

        for size in [threshold - 1, threshold, threshold + USMFormat.blockSize] {
            var data = [UInt8](repeating: 0, count: size)
            cipher.decryptLegacyVideo(&data)
            let changed = data.contains { $0 != 0 }
            #expect(changed == USMFormat.isMasked(payloadSize: size))
        }
    }
}
