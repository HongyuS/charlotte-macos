// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Testing

@Suite("IVF Zero-Copy Container, Splicer, and VP9 Parser")
struct IVFTests {
    // MARK: - VP9 Keyframe & Card Section

    @Test
    func `VP9FrameParser detects keyframes and rejects inter or show-existing frames`() {
        #expect(VP9FrameParser.isKeyframe(firstByte: 0x82)) // profile 0 keyframe
        #expect(!VP9FrameParser.isKeyframe(firstByte: 0x86)) // inter frame
        #expect(!VP9FrameParser.isKeyframe(firstByte: 0x88)) // show_existing_frame
        #expect(!VP9FrameParser.isKeyframe(Data()))
    }

    @Test(
        "cardSection spans from the preceding keyframe to the following keyframe",
        arguments: [
            (5..<7, 4..<8),
            (4..<8, 4..<8),
            (3..<5, 0..<8),
            (9..<11, 8..<12),
        ]
    )
    func cardSectionBoundaries(cardFrames: Range<Int>, expected: Range<Int>) throws {
        let pattern: [Bool] = [true, false, false, false]
        let descriptors = (0..<12).map { idx in
            IVFPacketDescriptor(timestamp: UInt64(idx), payloadRange: 0..<1, isKeyframe: pattern[idx % 4])
        }
        #expect(try IVFContainer.cardSection(packets: descriptors, cardFrames: cardFrames) == expected)
    }

    @Test
    func `cardSection rejects invalid ranges and streams without a leading keyframe`() {
        let noKeyframes = (0..<4).map { idx in
            IVFPacketDescriptor(timestamp: UInt64(idx), payloadRange: 0..<1, isKeyframe: false)
        }
        #expect(throws: IVFError.noLeadingKeyframe) {
            _ = try IVFContainer.cardSection(packets: noKeyframes, cardFrames: 1..<3)
        }
        #expect(throws: IVFError.invalidFrameRange) {
            _ = try IVFContainer.cardSection(packets: noKeyframes, cardFrames: 2..<2)
        }
        #expect(throws: IVFError.invalidFrameRange) {
            _ = try IVFContainer.cardSection(packets: noKeyframes, cardFrames: 2..<10)
        }
    }

    // MARK: - Zero-Copy IVF Reading & Splicing

    @Test
    func `IVFContainer parses zero-copy ranges and IVFSplicer replaces only the target section`() throws {
        try withTemporaryDirectory { dir in
            let origPackets: [(UInt64, Data)] = (0..<8).map { i in
                let lead: UInt8 = (i % 4 == 0) ? 0x82 : 0x86
                return (UInt64(i * 100), Data([lead, UInt8(i), 0xAA]))
            }
            let replPackets: [(UInt64, Data)] = (0..<4).map { i in
                let lead: UInt8 = (i == 0) ? 0x82 : 0x86
                return (UInt64(i), Data([lead, 0xFF, UInt8(i), 0xBB, 0xCC]))
            }

            let origURL = dir.appendingPathComponent("orig.ivf")
            let replURL = dir.appendingPathComponent("repl.ivf")
            let outURL = dir.appendingPathComponent("spliced.ivf")
            try makeIVF(packets: origPackets).write(to: origURL)
            try makeIVF(packets: replPackets).write(to: replURL)

            let original = try IVFContainer(contentsOf: origURL)
            let replacement = try IVFContainer(contentsOf: replURL)
            let section = try original.cardSection(for: 5..<7)
            #expect(section == 4..<8)

            try IVFSplicer.splice(original: original, replacement: replacement, section: section, outputURL: outURL)

            let spliced = try IVFContainer(contentsOf: outURL)
            #expect(spliced.header == original.header)
            #expect(spliced.packets.count == origPackets.count)

            for i in 0..<8 {
                // Timestamps must always come from the original stream.
                #expect(spliced.packets[i].timestamp == origPackets[i].0)
                let expectedPayload = section.contains(i) ? replPackets[i - section.lowerBound].1 : origPackets[i].1
                #expect(spliced.payloadSlice(for: spliced.packets[i]) == expectedPayload)
            }
        }
    }

    @Test
    func `IVFContainer rejects corrupt headers and truncated packets`() {
        #expect(throws: IVFError.invalidHeader) {
            _ = try IVFContainer(data: Data("NOPE".utf8) + Data(count: 32))
        }
        let valid = makeIVF(packets: [(0, Data([0x82, 1, 2, 3, 4]))])
        #expect(throws: IVFError.truncatedPacket(offset: 32)) {
            _ = try IVFContainer(data: valid.dropLast(2))
        }
    }

    @Test
    func `IVFSplicer rejects replacement packet count mismatch`() throws {
        try withTemporaryDirectory { dir in
            let original = try IVFContainer(data: makeIVF(packets: [(0, Data([0x82])), (1, Data([0x86]))]))
            let replacement = try IVFContainer(data: makeIVF(packets: [(0, Data([0x82]))]))
            let outURL = dir.appendingPathComponent("bad.ivf")
            #expect(throws: IVFError.replacementPacketCountMismatch(expected: 2, actual: 1)) {
                try IVFSplicer.splice(original: original, replacement: replacement, section: 0..<2, outputURL: outURL)
            }
        }
    }

    // MARK: - VP9 Superframe Index & Stream Key Matcher

    @Test(
        "VP9 superframe index validator accepts valid 1..4 byte size encodings",
        arguments: [
            ([12, 34], 1),
            ([256, 256], 2),
            ([100, 300, 500], 3),
            ([64, 128, 192, 256], 4),
        ]
    )
    func validSuperframeIndicesAccepted(sizes: [Int], sizeBytes: Int) {
        let frame = makeVP9Superframe(subframeSizes: sizes, sizeBytes: sizeBytes)
        #expect(VP9FrameParser.endsInSuperframeIndex(frame))

        var badMarker = frame
        badMarker[badMarker.count - 1] ^= 0x01
        #expect(!VP9FrameParser.endsInSuperframeIndex(badMarker))

        var badTotal = frame
        badTotal.append(0x00)
        #expect(!VP9FrameParser.endsInSuperframeIndex(badTotal))
    }

    @Test
    func `VP9SuperframeMatcher matches the encrypting AES key and skips frames inside clear prefix`() throws {
        func buildStreamUSM(aesKey: Data, halfSize: Int) throws -> (Data, UInt64) {
            let nonce: UInt64 = 0x1122334455667788
            let frame = makeVP9Superframe(subframeSizes: [halfSize, halfSize], sizeBytes: 2)
            var chunks = makeVideoHeaderChunk(nonce: nonce)
            for frameTime in UInt32(0)..<4 {
                var payload = Data()
                if frameTime == 0 {
                    payload.append(Data(count: IVFContainer.headerSize))
                }
                payload.appendUInt32LE(UInt32(frame.count))
                payload.appendUInt64LE(UInt64(frameTime))
                payload.append(frame)

                var encrypted = Array(payload)
                try USMVideoCipher.decryptStream(&encrypted, aesKey: aesKey, nonce: nonce, frameTime: frameTime)
                chunks.append(makeUSMChunk(signature: "@SFV", payload: Data(encrypted), frameTime: frameTime))
            }
            return (chunks, nonce)
        }

        let goodKey = Data([0xF9, 0xE9, 0xE1, 0xC5, 0xCF, 0x3A, 0x68, 0xDE, 0xFF, 0xA0, 0xA4, 0xD3, 0xDF, 0x66, 0x58, 0x36])
        let wrongKey = Data(repeating: 0, count: 16)

        let (normalUSM, nonce) = try buildStreamUSM(aesKey: goodKey, halfSize: 256)
        let normalSamples = try VP9SuperframeMatcher.sampleFrames(from: USMChunkReader(data: normalUSM))
        #expect(normalSamples.count == 4)
        #expect(try VP9SuperframeMatcher.matchesAESKey(sample: normalSamples, nonce: nonce, aesKey: goodKey))
        #expect(try !VP9SuperframeMatcher.matchesAESKey(sample: normalSamples, nonce: nonce, aesKey: wrongKey))

        // Frames ending within 0..<0x40 are never encrypted and must be excluded.
        // With halfSize = 20 (frame = 46 B): chunk 0 ends at 32+12+46 = 90 (> 64, encrypted),
        // while chunks 1..3 end at 12+46 = 58 (<= 64, clear and skipped).
        let (mixedUSM, mixedNonce) = try buildStreamUSM(aesKey: goodKey, halfSize: 20)
        let mixedSamples = try VP9SuperframeMatcher.sampleFrames(from: USMChunkReader(data: mixedUSM))
        #expect(mixedSamples.count == 1)
        #expect(try !VP9SuperframeMatcher.matchesAESKey(sample: mixedSamples, nonce: mixedNonce, aesKey: wrongKey))

        // With halfSize = 5 (frame = 16 B): even chunk 0 ends at 32+12+16 = 60 (<= 64), so all are skipped.
        let (tinyUSM, tinyNonce) = try buildStreamUSM(aesKey: goodKey, halfSize: 5)
        let tinySamples = try VP9SuperframeMatcher.sampleFrames(from: USMChunkReader(data: tinyUSM))
        #expect(tinySamples.isEmpty)
        #expect(try !VP9SuperframeMatcher.matchesAESKey(sample: tinySamples, nonce: tinyNonce, aesKey: wrongKey))
    }
}
