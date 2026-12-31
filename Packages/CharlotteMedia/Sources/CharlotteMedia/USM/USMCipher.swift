// SPDX-License-Identifier: GPL-3.0-only

import CommonCrypto
import Foundation

/// Dual-generation CRIWARE `.usm` video payload decryptor.
///
/// Supports both:
/// - Pre-7.1 56-bit chained 32-byte XOR mask decryption (SIMD 64-bit word-aligned).
/// - v7.1+ AES-128-CTR decryption via Apple `CommonCrypto` (hardware ARMv8 AES).
public struct USMVideoCipher: Sendable {
    public let videoMask1: [UInt8]
    public let videoMask2: [UInt8]
    private let mask1Words: SIMD4<UInt64>
    private let mask2Words: SIMD4<UInt64>

    public init(combinedKey: UInt64) {
        let m1 = Self.buildMask(for: combinedKey)
        let m2 = m1.map { $0 ^ 0xFF }
        self.videoMask1 = m1
        self.videoMask2 = m2
        self.mask1Words = Self.loadSIMD4(m1)
        self.mask2Words = Self.loadSIMD4(m2)
    }

    /// Expands a 56-bit combined key into the 32-byte pre-7.1 `video_mask1`.
    public static func buildMask(for key: UInt64) -> [UInt8] {
        let k0 = UInt8(truncatingIfNeeded: key)
        let k1 = UInt8(truncatingIfNeeded: key >> 8)
        let k2 = UInt8(truncatingIfNeeded: key >> 16)
        let k3 = UInt8(truncatingIfNeeded: key >> 24)
        let k4 = UInt8(truncatingIfNeeded: key >> 32)
        let k5 = UInt8(truncatingIfNeeded: key >> 40)
        let k6 = UInt8(truncatingIfNeeded: key >> 48)

        var m = [UInt8](repeating: 0, count: USMFormat.blockSize)
        m[0x00] = k0
        m[0x01] = k1
        m[0x02] = k2
        m[0x03] = k3 &- 0x34
        m[0x04] = k4 &+ 0xF9
        m[0x05] = k5 ^ 0x13
        m[0x06] = k6 &+ 0x61
        m[0x07] = m[0x00] ^ 0xFF
        m[0x08] = m[0x02] &+ m[0x01]
        m[0x09] = m[0x01] &- m[0x07]
        m[0x0A] = m[0x02] ^ 0xFF
        m[0x0B] = m[0x01] ^ 0xFF
        m[0x0C] = m[0x0B] &+ m[0x09]
        m[0x0D] = m[0x08] &- m[0x03]
        m[0x0E] = m[0x0D] ^ 0xFF
        m[0x0F] = m[0x0A] &- m[0x0B]
        m[0x10] = m[0x08] &- m[0x0F]
        m[0x11] = m[0x10] ^ m[0x07]
        m[0x12] = m[0x0F] ^ 0xFF
        m[0x13] = m[0x03] ^ 0x10
        m[0x14] = m[0x04] &- 0x32
        m[0x15] = m[0x05] &+ 0xED
        m[0x16] = m[0x06] ^ 0xF3
        m[0x17] = m[0x13] &- m[0x0F]
        m[0x18] = m[0x15] &+ m[0x07]
        m[0x19] = 0x21 &- m[0x13]
        m[0x1A] = m[0x14] ^ m[0x17]
        m[0x1B] = m[0x16] &+ m[0x16]
        m[0x1C] = m[0x17] &+ 0x44
        m[0x1D] = m[0x03] &+ m[0x04]
        m[0x1E] = m[0x05] &- m[0x16]
        m[0x1F] = m[0x1D] ^ m[0x13]
        return m
    }

    /// Decrypts a pre-7.1 video payload in place using 64-bit word-aligned chained XOR.
    public func decryptLegacyVideo(_ buffer: inout [UInt8]) {
        guard USMFormat.isMasked(payloadSize: buffer.count) else {
            return
        }
        buffer.withUnsafeMutableBytes { raw in
            decryptLegacyVideo(raw)
        }
    }

    /// Decrypts a pre-7.1 video payload in place within `Data`.
    public func decryptLegacyVideo(_ data: inout Data) {
        guard USMFormat.isMasked(payloadSize: data.count) else {
            return
        }
        data.withUnsafeMutableBytes { raw in
            decryptLegacyVideo(raw)
        }
    }

    /// Decrypts a pre-7.1 video payload in place within a mutable raw byte buffer.
    ///
    /// Layout:
    /// - `0x00 ..< 0x40`: clear header bytes (untouched)
    /// - `0x40 ..< 0x140`: 8-block head, masked with `mask1 ^ runningXOR(decryptedBody[0..<8])`
    /// - `0x140 ..< end`: chained body where even blocks equal `runningXOR ^ mask2` and odd blocks equal `runningXOR`
    public func decryptLegacyVideo(_ raw: UnsafeMutableRawBufferPointer) {
        let count = raw.count
        guard USMFormat.isMasked(payloadSize: count), let base = raw.baseAddress else {
            return
        }

        let blockSize = USMFormat.blockSize
        let rows = (count - USMFormat.cipherStart) / blockSize
        let m1 = mask1Words
        let m2 = mask2Words

        var running = SIMD4<UInt64>.zero
        var lastPlain = SIMD4<UInt64>.zero

        var bodyOffset = USMFormat.cipherStart
        for row in 0..<rows {
            let cipher = Self.loadSIMD4(from: base, at: bodyOffset)
            running ^= cipher
            let plain = (row & 1 == 0) ? (running ^ m2) : running
            Self.storeSIMD4(plain, to: base, at: bodyOffset)
            lastPlain = plain
            bodyOffset += blockSize
        }

        // Partial trailing block uses the next chained mask: lastPlain ^ mask2.
        let tailStart = USMFormat.cipherStart + rows * blockSize
        if tailStart < count {
            let tailMask = lastPlain ^ m2
            withUnsafeBytes(of: tailMask) { tailMaskBytes in
                let remaining = count - tailStart
                for i in 0..<remaining {
                    raw[tailStart + i] ^= tailMaskBytes[i]
                }
            }
        }

        // Head (8 blocks at 0x40..<0x140) depends on the first 8 decrypted body blocks.
        var headMask = m1
        for blockIndex in 0..<8 {
            let decryptedBody = Self.loadSIMD4(from: base, at: USMFormat.cipherStart + blockIndex * blockSize)
            headMask ^= decryptedBody
            let headOffset = USMFormat.maskStart + blockIndex * blockSize
            let headWord = Self.loadSIMD4(from: base, at: headOffset)
            Self.storeSIMD4(headWord ^ headMask, to: base, at: headOffset)
        }
    }

    /// Decrypts a v7.1+ video payload in place using AES-128-CTR on bytes `0x40..`.
    ///
    /// IV layout (16 bytes): `bigEndian(UInt64(nonce)) || bigEndian(UInt32(frameTime)) || 0x00000000`.
    public static func decryptStream(
        _ buffer: inout [UInt8],
        aesKey: Data,
        nonce: UInt64,
        frameTime: UInt32
    ) throws {
        try buffer.withUnsafeMutableBytes { raw in
            try decryptStream(raw, aesKey: aesKey, nonce: nonce, frameTime: frameTime)
        }
    }

    /// Decrypts a v7.1+ video payload in place within `Data` using AES-128-CTR on bytes `0x40..`.
    public static func decryptStream(
        _ data: inout Data,
        aesKey: Data,
        nonce: UInt64,
        frameTime: UInt32
    ) throws {
        try data.withUnsafeMutableBytes { raw in
            try decryptStream(raw, aesKey: aesKey, nonce: nonce, frameTime: frameTime)
        }
    }

    /// Decrypts a v7.1+ video payload in place within a mutable raw byte buffer.
    public static func decryptStream(
        _ raw: UnsafeMutableRawBufferPointer,
        aesKey: Data,
        nonce: UInt64,
        frameTime: UInt32
    ) throws {
        guard aesKey.count == kCCKeySizeAES128 else {
            throw USMError.invalidAESKeyLength(aesKey.count)
        }
        guard raw.count > USMFormat.maskStart, let base = raw.baseAddress else {
            return
        }

        var iv = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        let nonceBE = nonce.bigEndian
        let timeBE = frameTime.bigEndian
        withUnsafeBytes(of: nonceBE) { src in
            for i in 0..<8 { iv[i] = src[i] }
        }
        withUnsafeBytes(of: timeBE) { src in
            for i in 0..<4 { iv[8 + i] = src[i] }
        }

        let bodyPtr = base.advanced(by: USMFormat.maskStart)
        let bodyLength = raw.count - USMFormat.maskStart

        var cryptor: CCCryptorRef?
        let createStatus: CCCryptorStatus = aesKey.withUnsafeBytes { keyRaw in
            iv.withUnsafeBytes { ivRaw in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivRaw.baseAddress,
                    keyRaw.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let activeCryptor = cryptor else {
            throw USMError.cryptoFailure(status: createStatus)
        }
        defer { CCCryptorRelease(activeCryptor) }

        var dataOutMoved = 0
        let updateStatus = CCCryptorUpdate(
            activeCryptor,
            bodyPtr,
            bodyLength,
            bodyPtr,
            bodyLength,
            &dataOutMoved
        )
        guard updateStatus == kCCSuccess, dataOutMoved == bodyLength else {
            throw USMError.cryptoFailure(status: updateStatus)
        }
    }

    @inline(__always)
    private static func loadSIMD4(_ bytes: [UInt8]) -> SIMD4<UInt64> {
        bytes.withUnsafeBytes { raw in
            loadSIMD4(from: raw.baseAddress!, at: 0)
        }
    }

    @inline(__always)
    private static func loadSIMD4(from base: UnsafeRawPointer, at offset: Int) -> SIMD4<UInt64> {
        let p = base.advanced(by: offset)
        return SIMD4<UInt64>(
            p.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
            p.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
            p.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
            p.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        )
    }

    @inline(__always)
    private static func storeSIMD4(_ value: SIMD4<UInt64>, to base: UnsafeMutableRawPointer, at offset: Int) {
        let p = base.advanced(by: offset)
        p.storeBytes(of: value[0], toByteOffset: 0, as: UInt64.self)
        p.storeBytes(of: value[1], toByteOffset: 8, as: UInt64.self)
        p.storeBytes(of: value[2], toByteOffset: 16, as: UInt64.self)
        p.storeBytes(of: value[3], toByteOffset: 24, as: UInt64.self)
    }
}
