// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Parsed CRIWARE `.hca` audio container supporting header de-obfuscation,
/// cipher `0x38` decryption, and per-block CRC-16 recomputation.
public struct HCAFile: Sendable, Equatable {
    public static let cipherNone: UInt16 = 0
    public static let cipherType56: UInt16 = 0x38

    public private(set) var header: [UInt8]
    public private(set) var data: [UInt8]
    public let blockCount: UInt32
    public let blockSize: UInt16
    public let channelCount: UInt8
    public let sampleRate: UInt32
    public private(set) var cipherType: UInt16
    private let cipherOffset: Int

    /// Loads and parses an `.hca` file from disk.
    public init(contentsOf url: URL) throws {
        let blob = try Data(contentsOf: url)
        try self.init(data: blob)
    }

    /// Parses an `.hca` stream from raw bytes.
    public init(data blob: Data) throws {
        guard blob.count >= 8 else {
            throw HCAError.corruptHeader
        }
        let dataOffset: Int = blob.withUnsafeBytes { raw in
            Int(readUInt16BE(raw, at: 6))
        }
        guard dataOffset >= 10, dataOffset <= blob.count else {
            throw HCAError.corruptHeader
        }

        var headerBytes = [UInt8](repeating: 0, count: dataOffset)
        blob.copyBytes(to: &headerBytes, count: dataOffset)
        // Reserve the mandatory trailing 2-byte CRC-16 slot so chunks can never overlap it.
        let headerBodyLimit = headerBytes.count - 2

        var parsedBlockCount: UInt32 = 0
        var parsedBlockSize: UInt16 = 0
        var parsedChannelCount: UInt8 = 0
        var parsedSampleRate: UInt32 = 0
        var parsedCipherType: UInt16 = 0
        var parsedCipherOffset = 0

        @inline(__always)
        func matchChunk(_ offset: Int, _ t0: UInt8, _ t1: UInt8, _ t2: UInt8, _ t3: UInt8) -> Bool {
            guard offset + 4 <= headerBodyLimit else { return false }
            let b0 = headerBytes[offset] & 0x7F
            let b1 = headerBytes[offset + 1] & 0x7F
            let b2 = headerBytes[offset + 2] & 0x7F
            let b3 = headerBytes[offset + 3] & 0x7F
            guard b0 == t0, b1 == t1, b2 == t2, b3 == t3 else { return false }
            headerBytes[offset] = b0
            headerBytes[offset + 1] = b1
            headerBytes[offset + 2] = b2
            headerBytes[offset + 3] = b3
            return true
        }

        @inline(__always)
        func readU16(_ offset: Int) throws -> UInt16 {
            guard offset + 2 <= headerBodyLimit else { throw HCAError.corruptHeader }
            return (UInt16(headerBytes[offset]) << 8) | UInt16(headerBytes[offset + 1])
        }

        @inline(__always)
        func readU32(_ offset: Int) throws -> UInt32 {
            guard offset + 4 <= headerBodyLimit else { throw HCAError.corruptHeader }
            return (UInt32(headerBytes[offset]) << 24)
                | (UInt32(headerBytes[offset + 1]) << 16)
                | (UInt32(headerBytes[offset + 2]) << 8)
                | UInt32(headerBytes[offset + 3])
        }

        // "HCA\0"
        guard matchChunk(0, 0x48, 0x43, 0x41, 0x00) else {
            throw HCAError.corruptHeader
        }
        var offset = 8

        // "fmt\0" (16 bytes)
        guard matchChunk(offset, 0x66, 0x6D, 0x74, 0x00) else {
            throw HCAError.missingFmtChunk
        }
        guard offset + 16 <= headerBodyLimit else {
            throw HCAError.corruptHeader
        }
        parsedChannelCount = headerBytes[offset + 4]
        parsedSampleRate = (UInt32(headerBytes[offset + 5]) << 16)
            | (UInt32(headerBytes[offset + 6]) << 8)
            | UInt32(headerBytes[offset + 7])
        parsedBlockCount = try readU32(offset + 8)
        offset += 16

        // "comp" (16 bytes) or "dec\0" (12 bytes)
        let compChunkSize: Int
        if matchChunk(offset, 0x63, 0x6F, 0x6D, 0x70) {
            compChunkSize = 16
        } else if matchChunk(offset, 0x64, 0x65, 0x63, 0x00) {
            compChunkSize = 12
        } else {
            throw HCAError.missingCompChunk
        }
        guard offset + compChunkSize <= headerBodyLimit else {
            throw HCAError.corruptHeader
        }
        parsedBlockSize = try readU16(offset + 4)
        offset += compChunkSize

        if parsedBlockSize == 0 {
            throw HCAError.zeroBlockSize
        }

        // Optional "vbr\0" (8 bytes)
        if matchChunk(offset, 0x76, 0x62, 0x72, 0x00) {
            guard offset + 8 <= headerBodyLimit else { throw HCAError.corruptHeader }
            offset += 8
        }
        // Optional "ath\0" (6 bytes)
        if matchChunk(offset, 0x61, 0x74, 0x68, 0x00) {
            guard offset + 6 <= headerBodyLimit else { throw HCAError.corruptHeader }
            offset += 6
        }
        // Optional "loop" (16 bytes)
        if matchChunk(offset, 0x6C, 0x6F, 0x6F, 0x70) {
            guard offset + 16 <= headerBodyLimit else { throw HCAError.corruptHeader }
            offset += 16
        }
        // Optional "ciph" (6 bytes)
        if matchChunk(offset, 0x63, 0x69, 0x70, 0x68) {
            guard offset + 6 <= headerBodyLimit else { throw HCAError.corruptHeader }
            let type = try readU16(offset + 4)
            guard type == Self.cipherNone || type == Self.cipherType56 else {
                throw HCAError.invalidCipherType(type)
            }
            parsedCipherType = type
            parsedCipherOffset = offset
            offset += 6
        }
        // Optional "rva\0" (8 bytes)
        if matchChunk(offset, 0x72, 0x76, 0x61, 0x00) {
            guard offset + 8 <= headerBodyLimit else { throw HCAError.corruptHeader }
            offset += 8
        }
        // Optional "comm" (5 + length bytes)
        if matchChunk(offset, 0x63, 0x6F, 0x6D, 0x6D) {
            guard offset + 5 <= headerBodyLimit else { throw HCAError.corruptHeader }
            let commentLength = Int(headerBytes[offset + 4])
            guard offset + 5 + commentLength <= headerBodyLimit else {
                throw HCAError.corruptHeader
            }
            offset += 5 + commentLength
        }
        // Optional "pad\0" (4 bytes)
        if matchChunk(offset, 0x70, 0x61, 0x64, 0x00) {
            offset += 4
        }

        self.header = headerBytes
        self.blockCount = parsedBlockCount
        self.blockSize = parsedBlockSize
        self.channelCount = parsedChannelCount
        self.sampleRate = parsedSampleRate
        self.cipherType = parsedCipherType
        self.cipherOffset = parsedCipherOffset

        let (expectedBodyBytes, overflow) = Int(parsedBlockSize).multipliedReportingOverflow(
            by: Int(parsedBlockCount)
        )
        let availableBytes = blob.count - dataOffset
        let bodyLength = overflow ? availableBytes : min(availableBytes, expectedBodyBytes)
        var bodyBytes = [UInt8](repeating: 0, count: bodyLength)
        if bodyLength > 0 {
            blob.withUnsafeBytes { raw in
                bodyBytes.withUnsafeMutableBytes { dst in
                    dst.copyMemory(
                        from: UnsafeRawBufferPointer(
                            rebasing: raw[dataOffset..<(dataOffset + bodyLength)]
                        )
                    )
                }
            }
        }
        self.data = bodyBytes

        updateHeaderCRC()
    }

    /// Recomputes and updates the trailing 2-byte big-endian CRC-16 of `header`.
    public mutating func updateHeaderCRC() {
        guard header.count >= 2 else { return }
        let crc = HCACRC16.checksum(header[..<(header.count - 2)])
        header[header.count - 2] = UInt8(crc >> 8)
        header[header.count - 1] = UInt8(crc & 0xFF)
    }

    /// Decrypts the HCA audio blocks in place if `cipherType == 0x38`.
    ///
    /// Clears `ciph` type to `0` and updates the header CRC-16.
    public mutating func decrypt(key: DecryptionKey) {
        guard cipherType != Self.cipherNone else {
            return
        }
        let table = HCACipher.buildTable(for: key.combined)
        table.withUnsafeBufferPointer { lut in
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] = lut[Int(buf[i])]
                }
            }
        }

        cipherType = Self.cipherNone
        header[cipherOffset + 4] = 0
        header[cipherOffset + 5] = 0
        updateHeaderCRC()
    }

    /// Recomputes the trailing 2-byte big-endian CRC-16 of every complete audio block in `data`.
    public mutating func recomputeBlockCRCs() throws {
        let stride = Int(blockSize)
        guard stride >= 2 else {
            throw HCAError.corruptHeader
        }
        let fullBlocks = data.count / stride
        guard fullBlocks > 0 else { return }

        let payloadSpan = stride - 2
        HCACRC16.table.withUnsafeBufferPointer { lut in
            data.withUnsafeMutableBufferPointer { buf in
                for blockIndex in 0..<fullBlocks {
                    let base = blockIndex * stride
                    var crc: UInt16 = 0
                    for j in 0..<payloadSpan {
                        let byte = buf[base + j]
                        crc = (crc << 8) ^ lut[Int((crc >> 8) ^ UInt16(byte))]
                    }
                    buf[base + payloadSpan] = UInt8(crc >> 8)
                    buf[base + payloadSpan + 1] = UInt8(crc & 0xFF)
                }
            }
        }
    }

    /// Returns the concatenated `header + data` bytes ready for piping to `ffmpeg`.
    public func serializedData() -> Data {
        var result = Data(capacity: header.count + data.count)
        result.append(contentsOf: header)
        result.append(contentsOf: data)
        return result
    }

    /// Recomputes per-block CRC-16 checksums and writes `header + data` to `url`.
    public mutating func save(to url: URL) throws {
        try recomputeBlockCRCs()
        try serializedData().write(to: url, options: .atomic)
    }
}
