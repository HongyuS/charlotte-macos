// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation

/// Reason offline pre-7.1 key cracking declined to return a key.
public enum CrackDeclineReason: Error, Sendable, Equatable {
    /// File uses the v7.1+ AES-128-CTR stream cipher (`nonce != nil`) and cannot be cracked offline.
    case streamCipherNotCrackable
    /// File contains no IVF (`DKIF`) video stream.
    case noIVFVideoStream
    /// File contains fewer than ``USMKeyCracker/minSampleBytes`` bytes of distinct masked video blocks.
    case insufficientEncryptedVideo(bytes: Int)
    /// File contains only one distinct masked video payload, so split-half validation is impossible.
    case singleDistinctPayload
    /// Both halves solved cleanly but converged to different 56-bit masks.
    case halvesDisagreed(sampledBytes: Int)
}

/// Outcome of ``USMKeyCracker/crackKey(at:onProgress:)``.
public enum CrackResult: Sendable, Equatable {
    /// Both independent halves converged to the exact same 56-bit key.
    case recovered(key: DecryptionKey, analyzedBlocks: Int)
    /// Cracking could not prove a valid key.
    case declined(CrackDeclineReason)
}

/// Offline statistical 56-bit key cracker for pre-7.1 CRIWARE `.usm` video streams.
///
/// Mirrors upstream `stages/crack.py` with identical stage dependency order,
/// beam widths (`300` for bytes 1+2, `50` for remaining bytes), odd-block bigram
/// calibration, and strict split-half agreement verification.
public enum USMKeyCracker {
    /// Shared sample budget across both halves (10 MB total).
    public static let sampleBytes = 10_000_000
    /// Minimum masked video bytes required before attempting recovery.
    public static let minSampleBytes = 100_000
    /// Beam width for single-byte stages.
    public static let beamWidth = 50
    /// Beam width for the initial 16-bit `(byte 1, byte 2)` stage.
    public static let wideBeamWidth = 300
    /// Total integer bigram weight split between `00,00` and `FF,FF` terms.
    public static let bigramWeight = 25
    /// Minimum odd-block `00,00` + `FF,FF` hits required to calibrate dynamically.
    public static let bigramMinHits = 100
    public static let bigramRatioMin = 1.0
    public static let bigramRatioMax = 5.0
    public static let bigramFallbackZeroWeight = 10
    public static let bigramFallbackFFWeight = 4

    /// Identifier for each of the 6 dependency-ordered expansion stages.
    public enum StageID: Int, CaseIterable, Sendable {
        case bytes1And2 = 0
        case byte0 = 1
        case byte3 = 2
        case byte4 = 3
        case byte6 = 4
        case byte5 = 5
    }

    /// Descriptor of a single beam-search stage and the mask indices/adjacent pairs it unlocks.
    public struct StageDescriptor: Sendable, Equatable {
        public let id: StageID
        public let span: Int
        public let beam: Int
        public let entries: [Int]
        public let pairs: [Int]
    }

    /// Dependency-ordered stage schedule matching upstream `STAGES = plan_stages()`.
    public static let stages: [StageDescriptor] = {
        let specs: [(StageID, Int, Int, [Int])] = [
            (.bytes1And2, 0x10000, wideBeamWidth, [0x01, 0x02, 0x08, 0x0A, 0x0B, 0x0F, 0x10, 0x12]),
            (.byte0, 0x100, beamWidth, [0x00, 0x07, 0x09, 0x0C, 0x11]),
            (.byte3, 0x100, beamWidth, [0x03, 0x0D, 0x0E, 0x13, 0x17, 0x19, 0x1C]),
            (.byte4, 0x100, beamWidth, [0x04, 0x14, 0x1A, 0x1D, 0x1F]),
            (.byte6, 0x100, beamWidth, [0x06, 0x16, 0x1B]),
            (.byte5, 0x100, beamWidth, [0x05, 0x15, 0x18, 0x1E]),
        ]

        var known = Set<Int>()
        var scored = Set<Int>()
        var built: [StageDescriptor] = []
        built.reserveCapacity(specs.count)

        for (id, span, beam, entries) in specs {
            known.formUnion(entries)
            var pairs: [Int] = []
            for j in 0..<(USMFormat.blockSize - 1) {
                if !scored.contains(j) && known.contains(j) && known.contains(j + 1) {
                    pairs.append(j)
                }
            }
            scored.formUnion(pairs)
            built.append(StageDescriptor(id: id, span: span, beam: beam, entries: entries, pairs: pairs))
        }
        return built
    }()

    /// Applies one stage's expansion equations to a 32-byte candidate mask in place.
    @inline(__always)
    public static func expand(stage: StageID, mask m: inout [UInt8], value: Int) {
        switch stage {
        case .bytes1And2:
            m[0x01] = UInt8((value >> 8) & 0xFF)
            m[0x02] = UInt8(value & 0xFF)
            m[0x08] = m[0x02] &+ m[0x01]
            m[0x0A] = m[0x02] ^ 0xFF
            m[0x0B] = m[0x01] ^ 0xFF
            m[0x0F] = m[0x0A] &- m[0x0B]
            m[0x10] = m[0x08] &- m[0x0F]
            m[0x12] = m[0x0F] ^ 0xFF
        case .byte0:
            m[0x00] = UInt8(value & 0xFF)
            m[0x07] = m[0x00] ^ 0xFF
            m[0x09] = m[0x01] &- m[0x07]
            m[0x0C] = m[0x0B] &+ m[0x09]
            m[0x11] = m[0x10] ^ m[0x07]
        case .byte3:
            m[0x03] = UInt8(value & 0xFF)
            m[0x0D] = m[0x08] &- m[0x03]
            m[0x0E] = m[0x0D] ^ 0xFF
            m[0x13] = m[0x03] ^ 0x10
            m[0x17] = m[0x13] &- m[0x0F]
            m[0x19] = 0x21 &- m[0x13]
            m[0x1C] = m[0x17] &+ 0x44
        case .byte4:
            m[0x04] = UInt8(value & 0xFF)
            m[0x14] = m[0x04] &- 0x32
            m[0x1A] = m[0x14] ^ m[0x17]
            m[0x1D] = m[0x03] &+ m[0x04]
            m[0x1F] = m[0x1D] ^ m[0x13]
        case .byte6:
            m[0x06] = UInt8(value & 0xFF)
            m[0x16] = m[0x06] ^ 0xF3
            m[0x1B] = m[0x16] &+ m[0x16]
        case .byte5:
            m[0x05] = UInt8(value & 0xFF)
            m[0x15] = m[0x05] &+ 0xED
            m[0x18] = m[0x15] &+ m[0x07]
            m[0x1E] = m[0x05] &- m[0x16]
        }
    }

    /// Inverts ``USMVideoCipher/buildMask(for:)`` to recover the 56-bit ``DecryptionKey``.
    public static func keyFromMask(_ mask: [UInt8]) -> DecryptionKey {
        precondition(mask.count >= 7, "Mask must contain at least 7 bytes")
        let b0 = UInt64(mask[0x00])
        let b1 = UInt64(mask[0x01])
        let b2 = UInt64(mask[0x02])
        let b3 = UInt64(mask[0x03] &+ 0x34)
        let b4 = UInt64(mask[0x04] &- 0xF9)
        let b5 = UInt64(mask[0x05] ^ 0x13)
        let b6 = UInt64(mask[0x06] &- 0x61)
        let combined = b0
            | (b1 << 8)
            | (b2 << 16)
            | (b3 << 24)
            | (b4 << 32)
            | (b5 << 40)
            | (b6 << 48)
        return DecryptionKey(combined: combined)
    }

    /// Pre-computed unigram (`32 × 256`) and bigram (`31 × 65536`) score tables for one sample half.
    public struct ScoreTables: Sendable {
        public let unigram: [Int64]
        public let bigram: [Int64]
    }

    /// Incremental byte/bigram frequency accumulator for one independent sample half.
    public struct HalfStatistics: Sendable {
        private var rawUnigram: [Int32]
        private var rawBigram: [Int32]
        public private(set) var zeroPairs: Int = 0
        public private(set) var ffPairs: Int = 0
        public private(set) var blocks: Int = 0

        public init() {
            self.rawUnigram = [Int32](repeating: 0, count: USMFormat.blockSize * 256)
            self.rawBigram = [Int32](repeating: 0, count: (USMFormat.blockSize - 1) * 65536)
        }

        /// Incorporates one masked `@SFV` payload into this half's running-XOR statistics.
        ///
        /// Returns the number of chained body bytes (`rows * 32`) contributed.
        @discardableResult
        public mutating func add(payload: Data) -> Int {
            payload.withUnsafeBytes { raw in
                add(payload: raw)
            }
        }

        /// Incorporates one masked `@SFV` payload buffer into this half's running-XOR statistics.
        @discardableResult
        public mutating func add(payload raw: UnsafeRawBufferPointer) -> Int {
            let count = raw.count
            guard count >= USMFormat.cipherStart + USMFormat.blockSize, let base = raw.baseAddress else {
                return 0
            }

            let blockSize = USMFormat.blockSize
            let rows = (count - USMFormat.cipherStart) / blockSize
            guard rows > 0 else { return 0 }

            var running = SIMD4<UInt64>.zero
            var localZeroPairs = 0
            var localFFPairs = 0

            rawUnigram.withUnsafeMutableBufferPointer { uniBuf in
                rawBigram.withUnsafeMutableBufferPointer { biBuf in
                    let uniPtr = uniBuf.baseAddress!
                    let biPtr = biBuf.baseAddress!

                    for row in 0..<rows {
                        let ptr = base.advanced(by: USMFormat.cipherStart + row * blockSize)
                        let word = SIMD4<UInt64>(
                            ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                            ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                            ptr.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
                            ptr.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
                        )
                        running ^= word

                        withUnsafeBytes(of: running) { runBytes in
                            let b = runBytes.bindMemory(to: UInt8.self)
                            if (row & 1) == 0 {
                                // Even blocks equal plaintext ^ video_mask2.
                                var prev = Int(b[0])
                                uniPtr[prev] &+= 1
                                for j in 0..<31 {
                                    let next = Int(b[j + 1])
                                    uniPtr[(j + 1) * 256 + next] &+= 1
                                    biPtr[j * 65536 + (prev << 8) + next] &+= 1
                                    prev = next
                                }
                            } else {
                                // Odd blocks are plaintext and calibrate this file's 00,00 vs FF,FF ratio.
                                var prev = b[0]
                                for j in 1..<32 {
                                    let cur = b[j]
                                    if prev == 0 && cur == 0 {
                                        localZeroPairs += 1
                                    } else if prev == 0xFF && cur == 0xFF {
                                        localFFPairs += 1
                                    }
                                    prev = cur
                                }
                            }
                        }
                    }
                }
            }

            zeroPairs += localZeroPairs
            ffPairs += localFFPairs
            blocks += rows
            return rows * blockSize
        }

        /// Builds combined complement-symmetric unigram and ratio-weighted bigram score tables.
        public func buildScoreTables() -> ScoreTables {
            let zeroWeight: Int64
            let ffWeight: Int64
            if zeroPairs + ffPairs < USMKeyCracker.bigramMinHits {
                zeroWeight = Int64(USMKeyCracker.bigramFallbackZeroWeight)
                ffWeight = Int64(USMKeyCracker.bigramFallbackFFWeight)
            } else {
                let rawRatio = Double(zeroPairs) / Double(max(ffPairs, 1))
                let clamped = min(max(rawRatio, USMKeyCracker.bigramRatioMin), USMKeyCracker.bigramRatioMax)
                let roundedZero = (Double(USMKeyCracker.bigramWeight) * clamped / (1.0 + clamped))
                    .rounded(.toNearestOrEven)
                zeroWeight = Int64(roundedZero)
                ffWeight = Int64(USMKeyCracker.bigramWeight) - zeroWeight
            }

            var scoredUni = [Int64](repeating: 0, count: USMFormat.blockSize * 256)
            rawUnigram.withUnsafeBufferPointer { src in
                scoredUni.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<USMFormat.blockSize {
                        let base = j * 256
                        for b in 0..<256 {
                            dst[base + b] = Int64(src[base + b]) + Int64(src[base + (b ^ 0xFF)])
                        }
                    }
                }
            }

            var scoredBi = [Int64](repeating: 0, count: (USMFormat.blockSize - 1) * 65536)
            rawBigram.withUnsafeBufferPointer { src in
                scoredBi.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<(USMFormat.blockSize - 1) {
                        let base = j * 65536
                        for p in 0..<65536 {
                            dst[base + p] = ffWeight * Int64(src[base + p])
                                + zeroWeight * Int64(src[base + (p ^ 0xFFFF)])
                        }
                    }
                }
            }

            return ScoreTables(unigram: scoredUni, bigram: scoredBi)
        }
    }

    /// Collected split-half sample ready for solver evaluation.
    public struct Sample: Sendable {
        public let left: HalfStatistics
        public let right: HalfStatistics
        public let hasIVFHeader: Bool
        public let usedBytes: Int

        public init(left: HalfStatistics, right: HalfStatistics, hasIVFHeader: Bool, usedBytes: Int) {
            self.left = left
            self.right = right
            self.hasIVFHeader = hasIVFHeader
            self.usedBytes = usedBytes
        }
    }

    /// Runs the 6-stage dependency-ordered beam search on one half's score tables.
    public static func solve(_ tables: ScoreTables) -> [UInt8] {
        struct ScoredCandidate {
            var score: Int64
            var parentIndex: Int32
            var value: UInt16
        }

        let isHigher: (ScoredCandidate, ScoredCandidate) -> Bool = { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.parentIndex != rhs.parentIndex { return lhs.parentIndex < rhs.parentIndex }
            return lhs.value < rhs.value
        }

        // Current surviving beam: masks packed as `beamCount * 32` bytes.
        var beamCount = 1
        var beamMasks = [UInt8](repeating: 0, count: USMFormat.blockSize)
        var beamScores: [Int64] = [0]

        var nextMasks = [UInt8](repeating: 0, count: wideBeamWidth * USMFormat.blockSize)
        var nextScores = [Int64](repeating: 0, count: wideBeamWidth)
        var candidates: [ScoredCandidate] = []
        candidates.reserveCapacity(wideBeamWidth * 256)

        tables.unigram.withUnsafeBufferPointer { uniBuf in
            tables.bigram.withUnsafeBufferPointer { biBuf in
                let uni = uniBuf.baseAddress!
                let bi = biBuf.baseAddress!

                // Stage 0: bytes 1 and 2 (65,536 candidates, beam = 300)
                // Entries: 0x01, 0x02, 0x08, 0x0A, 0x0B, 0x0F, 0x10, 0x12
                // Pairs:   0x01 (1,2), 0x0A (10,11), 0x0F (15,16)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for value in 0..<0x10000 {
                        let m01 = UInt8(value >> 8)
                        let m02 = UInt8(value & 0xFF)
                        let m08 = m02 &+ m01
                        let m0A = m02 ^ 0xFF
                        let m0B = m01 ^ 0xFF
                        let m0F = m0A &- m0B
                        let m10 = m08 &- m0F
                        let m12 = m0F ^ 0xFF

                        var score = uni[0x01 * 256 + Int(m01)]
                        score &+= uni[0x02 * 256 + Int(m02)]
                        score &+= uni[0x08 * 256 + Int(m08)]
                        score &+= uni[0x0A * 256 + Int(m0A)]
                        score &+= uni[0x0B * 256 + Int(m0B)]
                        score &+= uni[0x0F * 256 + Int(m0F)]
                        score &+= uni[0x10 * 256 + Int(m10)]
                        score &+= uni[0x12 * 256 + Int(m12)]

                        score &+= bi[0x01 * 65536 + (Int(m01) << 8) + Int(m02)]
                        score &+= bi[0x0A * 65536 + (Int(m0A) << 8) + Int(m0B)]
                        score &+= bi[0x0F * 65536 + (Int(m0F) << 8) + Int(m10)]

                        candidates.append(
                            ScoredCandidate(score: score, parentIndex: 0, value: UInt16(value))
                        )
                    }

                    let keepCount = min(wideBeamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)

                    beamMasks = [UInt8](repeating: 0, count: keepCount * USMFormat.blockSize)
                    beamScores = [Int64](repeating: 0, count: keepCount)
                    for i in 0..<keepCount {
                        let c = candidates[i]
                        let v = Int(c.value)
                        let base = i * USMFormat.blockSize
                        let m01 = UInt8(v >> 8)
                        let m02 = UInt8(v & 0xFF)
                        let m08 = m02 &+ m01
                        let m0A = m02 ^ 0xFF
                        let m0B = m01 ^ 0xFF
                        let m0F = m0A &- m0B
                        let m10 = m08 &- m0F
                        let m12 = m0F ^ 0xFF
                        beamMasks[base + 0x01] = m01
                        beamMasks[base + 0x02] = m02
                        beamMasks[base + 0x08] = m08
                        beamMasks[base + 0x0A] = m0A
                        beamMasks[base + 0x0B] = m0B
                        beamMasks[base + 0x0F] = m0F
                        beamMasks[base + 0x10] = m10
                        beamMasks[base + 0x12] = m12
                        beamScores[i] = c.score
                    }
                    beamCount = keepCount
                }

                // Helper to materialize surviving beam for single-byte stages.
                func materialize(_ stageID: StageID, keepCount: Int) {
                    for i in 0..<keepCount {
                        let c = candidates[i]
                        let srcBase = Int(c.parentIndex) * USMFormat.blockSize
                        let dstBase = i * USMFormat.blockSize
                        for j in 0..<USMFormat.blockSize {
                            nextMasks[dstBase + j] = beamMasks[srcBase + j]
                        }
                        let v = UInt8(c.value)
                        switch stageID {
                        case .byte0:
                            let m00 = v
                            let m07 = m00 ^ 0xFF
                            let m09 = nextMasks[dstBase + 0x01] &- m07
                            let m0C = nextMasks[dstBase + 0x0B] &+ m09
                            let m11 = nextMasks[dstBase + 0x10] ^ m07
                            nextMasks[dstBase + 0x00] = m00
                            nextMasks[dstBase + 0x07] = m07
                            nextMasks[dstBase + 0x09] = m09
                            nextMasks[dstBase + 0x0C] = m0C
                            nextMasks[dstBase + 0x11] = m11
                        case .byte3:
                            let m03 = v
                            let m0D = nextMasks[dstBase + 0x08] &- m03
                            let m0E = m0D ^ 0xFF
                            let m13 = m03 ^ 0x10
                            let m17 = m13 &- nextMasks[dstBase + 0x0F]
                            let m19 = 0x21 &- m13
                            let m1C = m17 &+ 0x44
                            nextMasks[dstBase + 0x03] = m03
                            nextMasks[dstBase + 0x0D] = m0D
                            nextMasks[dstBase + 0x0E] = m0E
                            nextMasks[dstBase + 0x13] = m13
                            nextMasks[dstBase + 0x17] = m17
                            nextMasks[dstBase + 0x19] = m19
                            nextMasks[dstBase + 0x1C] = m1C
                        case .byte4:
                            let m04 = v
                            let m14 = m04 &- 0x32
                            let m1A = m14 ^ nextMasks[dstBase + 0x17]
                            let m1D = nextMasks[dstBase + 0x03] &+ m04
                            let m1F = m1D ^ nextMasks[dstBase + 0x13]
                            nextMasks[dstBase + 0x04] = m04
                            nextMasks[dstBase + 0x14] = m14
                            nextMasks[dstBase + 0x1A] = m1A
                            nextMasks[dstBase + 0x1D] = m1D
                            nextMasks[dstBase + 0x1F] = m1F
                        case .byte6:
                            let m06 = v
                            let m16 = m06 ^ 0xF3
                            let m1B = m16 &+ m16
                            nextMasks[dstBase + 0x06] = m06
                            nextMasks[dstBase + 0x16] = m16
                            nextMasks[dstBase + 0x1B] = m1B
                        case .byte5:
                            let m05 = v
                            let m15 = m05 &+ 0xED
                            let m18 = m15 &+ nextMasks[dstBase + 0x07]
                            let m1E = m05 &- nextMasks[dstBase + 0x16]
                            nextMasks[dstBase + 0x05] = m05
                            nextMasks[dstBase + 0x15] = m15
                            nextMasks[dstBase + 0x18] = m18
                            nextMasks[dstBase + 0x1E] = m1E
                        case .bytes1And2:
                            break
                        }
                        nextScores[i] = c.score
                    }
                    swap(&beamMasks, &nextMasks)
                    swap(&beamScores, &nextScores)
                    beamCount = keepCount
                }

                // Stage 1: byte 0 (entries: 0x00, 0x07, 0x09, 0x0C, 0x11; pairs: 0x00, 0x07, 0x08, 0x09, 0x0B, 0x10, 0x11)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for p in 0..<beamCount {
                        let base = p * USMFormat.blockSize
                        let parentScore = beamScores[p]
                        let m01 = beamMasks[base + 0x01]
                        let m08 = beamMasks[base + 0x08]
                        let m0A = beamMasks[base + 0x0A]
                        let m0B = beamMasks[base + 0x0B]
                        let m10 = beamMasks[base + 0x10]
                        let m12 = beamMasks[base + 0x12]
                        let m01Int = Int(m01)
                        let m08Int = Int(m08)
                        let m0AInt = Int(m0A)
                        let m0BShift = Int(m0B) << 8
                        let m10Shift = Int(m10) << 8
                        let m12Int = Int(m12)

                        for v in 0..<256 {
                            let m00 = UInt8(v)
                            let m07 = m00 ^ 0xFF
                            let m09 = m01 &- m07
                            let m0C = m0B &+ m09
                            let m11 = m10 ^ m07

                            var score = parentScore
                            score &+= uni[0x00 * 256 + Int(m00)]
                            score &+= uni[0x07 * 256 + Int(m07)]
                            score &+= uni[0x09 * 256 + Int(m09)]
                            score &+= uni[0x0C * 256 + Int(m0C)]
                            score &+= uni[0x11 * 256 + Int(m11)]

                            score &+= bi[0x00 * 65536 + (Int(m00) << 8) + m01Int]
                            score &+= bi[0x07 * 65536 + (Int(m07) << 8) + m08Int]
                            score &+= bi[0x08 * 65536 + (m08Int << 8) + Int(m09)]
                            score &+= bi[0x09 * 65536 + (Int(m09) << 8) + m0AInt]
                            score &+= bi[0x0B * 65536 + m0BShift + Int(m0C)]
                            score &+= bi[0x10 * 65536 + m10Shift + Int(m11)]
                            score &+= bi[0x11 * 65536 + (Int(m11) << 8) + m12Int]

                            candidates.append(
                                ScoredCandidate(score: score, parentIndex: Int32(p), value: UInt16(v))
                            )
                        }
                    }
                    let keepCount = min(beamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)
                    materialize(.byte0, keepCount: keepCount)
                }

                // Stage 2: byte 3 (entries: 0x03, 0x0D, 0x0E, 0x13, 0x17, 0x19, 0x1C; pairs: 0x02, 0x0C, 0x0D, 0x0E, 0x12)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for p in 0..<beamCount {
                        let base = p * USMFormat.blockSize
                        let parentScore = beamScores[p]
                        let m02Shift = Int(beamMasks[base + 0x02]) << 8
                        let m08 = beamMasks[base + 0x08]
                        let m0CShift = Int(beamMasks[base + 0x0C]) << 8
                        let m0F = beamMasks[base + 0x0F]
                        let m0FInt = Int(m0F)
                        let m12Shift = Int(beamMasks[base + 0x12]) << 8

                        for v in 0..<256 {
                            let m03 = UInt8(v)
                            let m0D = m08 &- m03
                            let m0E = m0D ^ 0xFF
                            let m13 = m03 ^ 0x10
                            let m17 = m13 &- m0F
                            let m19 = 0x21 &- m13
                            let m1C = m17 &+ 0x44

                            var score = parentScore
                            score &+= uni[0x03 * 256 + Int(m03)]
                            score &+= uni[0x0D * 256 + Int(m0D)]
                            score &+= uni[0x0E * 256 + Int(m0E)]
                            score &+= uni[0x13 * 256 + Int(m13)]
                            score &+= uni[0x17 * 256 + Int(m17)]
                            score &+= uni[0x19 * 256 + Int(m19)]
                            score &+= uni[0x1C * 256 + Int(m1C)]

                            score &+= bi[0x02 * 65536 + m02Shift + Int(m03)]
                            score &+= bi[0x0C * 65536 + m0CShift + Int(m0D)]
                            score &+= bi[0x0D * 65536 + (Int(m0D) << 8) + Int(m0E)]
                            score &+= bi[0x0E * 65536 + (Int(m0E) << 8) + m0FInt]
                            score &+= bi[0x12 * 65536 + m12Shift + Int(m13)]

                            candidates.append(
                                ScoredCandidate(score: score, parentIndex: Int32(p), value: UInt16(v))
                            )
                        }
                    }
                    let keepCount = min(beamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)
                    materialize(.byte3, keepCount: keepCount)
                }

                // Stage 3: byte 4 (entries: 0x04, 0x14, 0x1A, 0x1D, 0x1F; pairs: 0x03, 0x13, 0x19, 0x1C)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for p in 0..<beamCount {
                        let base = p * USMFormat.blockSize
                        let parentScore = beamScores[p]
                        let m03 = beamMasks[base + 0x03]
                        let m13 = beamMasks[base + 0x13]
                        let m17 = beamMasks[base + 0x17]
                        let m03Shift = Int(m03) << 8
                        let m13Shift = Int(m13) << 8
                        let m19Shift = Int(beamMasks[base + 0x19]) << 8
                        let m1CShift = Int(beamMasks[base + 0x1C]) << 8

                        for v in 0..<256 {
                            let m04 = UInt8(v)
                            let m14 = m04 &- 0x32
                            let m1A = m14 ^ m17
                            let m1D = m03 &+ m04
                            let m1F = m1D ^ m13

                            var score = parentScore
                            score &+= uni[0x04 * 256 + Int(m04)]
                            score &+= uni[0x14 * 256 + Int(m14)]
                            score &+= uni[0x1A * 256 + Int(m1A)]
                            score &+= uni[0x1D * 256 + Int(m1D)]
                            score &+= uni[0x1F * 256 + Int(m1F)]

                            score &+= bi[0x03 * 65536 + m03Shift + Int(m04)]
                            score &+= bi[0x13 * 65536 + m13Shift + Int(m14)]
                            score &+= bi[0x19 * 65536 + m19Shift + Int(m1A)]
                            score &+= bi[0x1C * 65536 + m1CShift + Int(m1D)]

                            candidates.append(
                                ScoredCandidate(score: score, parentIndex: Int32(p), value: UInt16(v))
                            )
                        }
                    }
                    let keepCount = min(beamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)
                    materialize(.byte4, keepCount: keepCount)
                }

                // Stage 4: byte 6 (entries: 0x06, 0x16, 0x1B; pairs: 0x06, 0x16, 0x1A, 0x1B)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for p in 0..<beamCount {
                        let base = p * USMFormat.blockSize
                        let parentScore = beamScores[p]
                        let m07Int = Int(beamMasks[base + 0x07])
                        let m17Int = Int(beamMasks[base + 0x17])
                        let m1AShift = Int(beamMasks[base + 0x1A]) << 8
                        let m1CInt = Int(beamMasks[base + 0x1C])

                        for v in 0..<256 {
                            let m06 = UInt8(v)
                            let m16 = m06 ^ 0xF3
                            let m1B = m16 &+ m16

                            var score = parentScore
                            score &+= uni[0x06 * 256 + Int(m06)]
                            score &+= uni[0x16 * 256 + Int(m16)]
                            score &+= uni[0x1B * 256 + Int(m1B)]

                            score &+= bi[0x06 * 65536 + (Int(m06) << 8) + m07Int]
                            score &+= bi[0x16 * 65536 + (Int(m16) << 8) + m17Int]
                            score &+= bi[0x1A * 65536 + m1AShift + Int(m1B)]
                            score &+= bi[0x1B * 65536 + (Int(m1B) << 8) + m1CInt]

                            candidates.append(
                                ScoredCandidate(score: score, parentIndex: Int32(p), value: UInt16(v))
                            )
                        }
                    }
                    let keepCount = min(beamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)
                    materialize(.byte6, keepCount: keepCount)
                }

                // Stage 5: byte 5 (entries: 0x05, 0x15, 0x18, 0x1E; pairs: 0x04, 0x05, 0x14, 0x15, 0x17, 0x18, 0x1D, 0x1E)
                do {
                    candidates.removeAll(keepingCapacity: true)
                    for p in 0..<beamCount {
                        let base = p * USMFormat.blockSize
                        let parentScore = beamScores[p]
                        let m04Shift = Int(beamMasks[base + 0x04]) << 8
                        let m06Int = Int(beamMasks[base + 0x06])
                        let m07 = beamMasks[base + 0x07]
                        let m14Shift = Int(beamMasks[base + 0x14]) << 8
                        let m16 = beamMasks[base + 0x16]
                        let m16Int = Int(m16)
                        let m17Shift = Int(beamMasks[base + 0x17]) << 8
                        let m19Int = Int(beamMasks[base + 0x19])
                        let m1DShift = Int(beamMasks[base + 0x1D]) << 8
                        let m1FInt = Int(beamMasks[base + 0x1F])

                        for v in 0..<256 {
                            let m05 = UInt8(v)
                            let m15 = m05 &+ 0xED
                            let m18 = m15 &+ m07
                            let m1E = m05 &- m16

                            var score = parentScore
                            score &+= uni[0x05 * 256 + Int(m05)]
                            score &+= uni[0x15 * 256 + Int(m15)]
                            score &+= uni[0x18 * 256 + Int(m18)]
                            score &+= uni[0x1E * 256 + Int(m1E)]

                            score &+= bi[0x04 * 65536 + m04Shift + Int(m05)]
                            score &+= bi[0x05 * 65536 + (Int(m05) << 8) + m06Int]
                            score &+= bi[0x14 * 65536 + m14Shift + Int(m15)]
                            score &+= bi[0x15 * 65536 + (Int(m15) << 8) + m16Int]
                            score &+= bi[0x17 * 65536 + m17Shift + Int(m18)]
                            score &+= bi[0x18 * 65536 + (Int(m18) << 8) + m19Int]
                            score &+= bi[0x1D * 65536 + m1DShift + Int(m1E)]
                            score &+= bi[0x1E * 65536 + (Int(m1E) << 8) + m1FInt]

                            candidates.append(
                                ScoredCandidate(score: score, parentIndex: Int32(p), value: UInt16(v))
                            )
                        }
                    }
                    let keepCount = min(beamWidth, candidates.count)
                    selectTopK(&candidates, count: keepCount, isHigher: isHigher)
                    materialize(.byte5, keepCount: keepCount)
                }
            }
        }

        var bestIndex = 0
        var bestScore = beamScores[0]
        for i in 1..<beamCount {
            if beamScores[i] > bestScore {
                bestScore = beamScores[i]
                bestIndex = i
            }
        }
        let base = bestIndex * USMFormat.blockSize
        return Array(beamMasks[base..<(base + USMFormat.blockSize)])
    }

    /// Collects up to ``sampleBytes`` of distinct masked `@SFV` payloads alternating between two halves.
    public static func collect(
        from url: URL,
        onProgress: ((_ bytesProcessed: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws -> Sample {
        let reader = try USMChunkReader(contentsOf: url)
        return try collect(from: reader, onProgress: onProgress)
    }

    /// Collects distinct masked `@SFV` payloads from an existing ``USMChunkReader``.
    public static func collect(
        from reader: USMChunkReader,
        onProgress: ((_ bytesProcessed: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws -> Sample {
        try Task.checkCancellation()
        var left = HalfStatistics()
        var right = HalfStatistics()
        var seenDigests = Set<SHA256.Digest>()
        var hasIVF: Bool?
        var dealRight = false
        var used = 0
        var chunkCount = 0
        var bytesProcessed: Int64 = 0
        let totalBytes = Int64(reader.data.count)

        try reader.forEachChunk { slice, payload in
            chunkCount += 1
            bytesProcessed += Int64(slice.header.totalSize)
            if chunkCount % 100 == 0 {
                try Task.checkCancellation()
                onProgress?(min(bytesProcessed, totalBytes), totalBytes)
            }

            guard slice.header.signature == USMFormat.signatureSFV && slice.header.isData else {
                return true
            }

            if hasIVF == nil {
                hasIVF = payload.count >= 4
                    && payload[0] == 0x44 // 'D'
                    && payload[1] == 0x4B // 'K'
                    && payload[2] == 0x49 // 'I'
                    && payload[3] == 0x46 // 'F'
            }

            guard USMFormat.isMasked(payloadSize: payload.count) else {
                return true
            }

            var hasher = SHA256()
            hasher.update(bufferPointer: payload)
            let digest = hasher.finalize()
            guard seenDigests.insert(digest).inserted else {
                return true
            }

            if dealRight {
                used += right.add(payload: payload)
            } else {
                used += left.add(payload: payload)
            }
            dealRight.toggle()

            return used < sampleBytes
        }

        try Task.checkCancellation()
        onProgress?(totalBytes, totalBytes)
        return Sample(left: left, right: right, hasIVFHeader: hasIVF ?? false, usedBytes: used)
    }

    /// Evaluates a collected split-half sample, returning the winning 32-byte mask only when both halves agree.
    public static func evaluate(_ sample: Sample) -> Result<[UInt8], CrackDeclineReason> {
        guard sample.right.blocks > 0 else {
            return .failure(.singleDistinctPayload)
        }

        let leftMask = solve(sample.left.buildScoreTables())
        let rightMask = solve(sample.right.buildScoreTables())
        guard leftMask == rightMask else {
            return .failure(.halvesDisagreed(sampledBytes: sample.usedBytes))
        }
        return .success(leftMask)
    }

    /// Recovers the 56-bit pre-7.1 decryption key from `url`, declining v7.1+ stream-cipher files or ambiguous signals.
    public static func crackKey(
        at url: URL,
        onProgress: ((_ bytesProcessed: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws -> CrackResult {
        let reader = try USMChunkReader(contentsOf: url)
        return try crackKey(in: reader, onProgress: onProgress)
    }

    /// Recovers the 56-bit pre-7.1 decryption key from an already-mapped ``USMChunkReader``.
    public static func crackKey(
        in reader: USMChunkReader,
        onProgress: ((_ bytesProcessed: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) throws -> CrackResult {
        if try UTFTableReader.videoNonce(in: reader) != nil {
            return .declined(.streamCipherNotCrackable)
        }

        let sample = try collect(from: reader, onProgress: onProgress)
        guard sample.hasIVFHeader else {
            return .declined(.noIVFVideoStream)
        }
        guard sample.usedBytes >= minSampleBytes else {
            return .declined(.insufficientEncryptedVideo(bytes: sample.usedBytes))
        }

        try Task.checkCancellation()
        switch evaluate(sample) {
        case .success(let mask):
            let totalBlocks = sample.left.blocks + sample.right.blocks
            return .recovered(key: keyFromMask(mask), analyzedBlocks: totalBlocks)
        case .failure(let reason):
            return .declined(reason)
        }
    }

}

private extension USMKeyCracker {
    /// Places the `k` highest-scoring candidates into `array[0..<k]` in linear expected time via Quickselect.
    static func selectTopK<C>(_ array: inout [C], count k: Int, isHigher: (C, C) -> Bool) {
        let n = array.count
        guard k > 0 && k < n else {
            if n > 1 {
                array.sort(by: isHigher)
            }
            return
        }

        var left = 0
        var right = n - 1
        while left < right {
            let mid = left + ((right - left) >> 1)
            // Median-of-three pivot selection avoids quadratic worst cases on pre-sorted inputs.
            if isHigher(array[mid], array[left]) { array.swapAt(left, mid) }
            if isHigher(array[right], array[left]) { array.swapAt(left, right) }
            if isHigher(array[mid], array[right]) { array.swapAt(mid, right) }
            let pivot = array[right]

            var store = left
            for i in left..<right {
                if isHigher(array[i], pivot) {
                    if i != store { array.swapAt(i, store) }
                    store += 1
                }
            }
            array.swapAt(store, right)

            if store == k {
                return
            } else if store < k {
                left = store + 1
            } else {
                right = store - 1
            }
        }
    }
}
