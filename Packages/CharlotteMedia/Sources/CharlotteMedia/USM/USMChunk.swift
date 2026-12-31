// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Constants and chunk framing primitives for CRIWARE Sofdec2 `.usm` containers.
public enum USMFormat {
    /// Size of every USM chunk header in bytes.
    public static let headerSize = 32
    /// Minimum valid `dataOffset` past byte 8 of a chunk.
    public static let minDataOffset = 0x18
    /// Byte offset inside a video payload where pre-7.1 masking and v7.1+ AES-CTR encryption begin.
    public static let maskStart = 0x40
    /// Byte offset inside a video payload where the pre-7.1 chained XOR body begins.
    public static let cipherStart = 0x140
    /// Minimum bytes after `maskStart` required for pre-7.1 masking to apply.
    public static let minMaskedLength = 0x200
    /// Block size of the pre-7.1 USM video cipher in bytes.
    public static let blockSize = 0x20

    public static let signatureCRID = Data("CRID".utf8)
    public static let signatureSFV = Data("@SFV".utf8)
    public static let signatureSFA = Data("@SFA".utf8)
    public static let signatureCUE = Data("@CUE".utf8)
    public static let signatureALP = Data("@ALP".utf8)

    public static let knownSignatures: Set<Data> = [
        signatureCRID,
        signatureSFV,
        signatureSFA,
        signatureCUE,
        signatureALP,
    ]

    /// Returns whether a pre-7.1 video payload of `payloadSize` bytes is masked.
    @inline(__always)
    public static func isMasked(payloadSize: Int) -> Bool {
        payloadSize >= maskStart + minMaskedLength
    }
}

/// Decoded 32-byte CRIWARE `.usm` chunk header.
public struct USMChunkHeader: Sendable, Equatable {
    public let signature: Data
    public let dataSize: UInt32
    public let dataOffset: UInt8
    public let paddingSize: UInt16
    public let channelNumber: UInt8
    public let dataType: UInt8
    public let frameTime: UInt32

    public init(
        signature: Data,
        dataSize: UInt32,
        dataOffset: UInt8,
        paddingSize: UInt16,
        channelNumber: UInt8,
        dataType: UInt8,
        frameTime: UInt32
    ) {
        self.signature = signature
        self.dataSize = dataSize
        self.dataOffset = dataOffset
        self.paddingSize = paddingSize
        self.channelNumber = channelNumber
        self.dataType = dataType
        self.frameTime = frameTime
    }

    /// Total byte size of this chunk on disk (`8 + dataSize`).
    @inline(__always)
    public var totalSize: Int {
        8 + Int(dataSize)
    }

    /// Whether this chunk carries elementary stream data (`dataType == 0`).
    @inline(__always)
    public var isData: Bool {
        dataType == 0
    }

    /// Parses a 32-byte header starting at `offset` in `buffer`.
    /// Matches upstream `struct.unpack(">4s I x B H B 2x B I 12x", raw)`.
    public static func parse(from buffer: UnsafeRawBufferPointer, at offset: Int) throws -> USMChunkHeader {
        guard offset >= 0,
              buffer.count - offset >= USMFormat.headerSize,
              let base = buffer.baseAddress else {
            throw USMError.truncatedChunk(offset: offset)
        }
        let sig = Data(bytes: base.advanced(by: offset), count: 4)
        let dataSize = readUInt32BE(buffer, at: offset + 4)
        let dataOffset = buffer[offset + 9]
        let paddingSize = readUInt16BE(buffer, at: offset + 10)
        let channelNumber = buffer[offset + 12]
        let dataType = buffer[offset + 15]
        let frameTime = readUInt32BE(buffer, at: offset + 16)
        return USMChunkHeader(
            signature: sig,
            dataSize: dataSize,
            dataOffset: dataOffset,
            paddingSize: paddingSize,
            channelNumber: channelNumber,
            dataType: dataType,
            frameTime: frameTime
        )
    }
}

/// Zero-copy descriptor pointing to a validated chunk payload inside a memory-mapped `.usm` buffer.
public struct USMChunkSlice: Sendable, Equatable {
    public let header: USMChunkHeader
    /// Byte range of the chunk payload relative to the start of the `.usm` file.
    public let payloadRange: Range<Int>

    public init(header: USMChunkHeader, payloadRange: Range<Int>) {
        self.header = header
        self.payloadRange = payloadRange
    }
}

/// Memory-mapped chunk walker over a CRIWARE `.usm` file or in-memory buffer.
public struct USMChunkReader: Sendable {
    public let data: Data

    public init(contentsOf url: URL) throws {
        self.data = try Data(contentsOf: url, options: .mappedIfSafe)
    }

    public init(data: Data) {
        self.data = data
    }

    /// Iterates over every chunk in sequence, yielding zero-copy payload byte ranges.
    ///
    /// Return `false` from `body` to stop walking early.
    public func forEachChunk(
        _ body: (USMChunkSlice, UnsafeRawBufferPointer) throws -> Bool
    ) throws {
        let totalLength = data.count
        try data.withUnsafeBytes { raw in
            var offset = 0
            while totalLength - offset >= USMFormat.headerSize {
                let header = try USMChunkHeader.parse(from: raw, at: offset)
                let dataOffset = Int(header.dataOffset)
                let paddingSize = Int(header.paddingSize)
                let payloadSize = Int64(header.dataSize) - Int64(dataOffset) - Int64(paddingSize)

                if payloadSize < 0 || dataOffset < USMFormat.minDataOffset {
                    throw USMError.corruptChunk(offset: offset)
                }

                let payloadStart = offset + USMFormat.headerSize + (dataOffset - USMFormat.minDataOffset)
                let payloadLength = Int(payloadSize)
                if payloadStart > totalLength || payloadLength > totalLength - payloadStart {
                    throw USMError.truncatedChunk(offset: offset)
                }

                let payloadEnd = payloadStart + payloadLength
                let slice = USMChunkSlice(header: header, payloadRange: payloadStart..<payloadEnd)
                let payloadBuffer = UnsafeRawBufferPointer(rebasing: raw[payloadStart..<payloadEnd])

                let shouldContinue = try body(slice, payloadBuffer)
                if !shouldContinue {
                    return
                }

                let nextOffset = payloadEnd + paddingSize
                if nextOffset <= offset || nextOffset > totalLength {
                    return
                }
                offset = nextOffset
            }
        }
    }
}

@inline(__always)
internal func readUInt16BE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
    (UInt16(buffer[offset]) << 8) | UInt16(buffer[offset + 1])
}

@inline(__always)
internal func readUInt32BE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
    (UInt32(buffer[offset]) << 24)
        | (UInt32(buffer[offset + 1]) << 16)
        | (UInt32(buffer[offset + 2]) << 8)
        | UInt32(buffer[offset + 3])
}

@inline(__always)
internal func readUInt64BE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
    (UInt64(readUInt32BE(buffer, at: offset)) << 32)
        | UInt64(readUInt32BE(buffer, at: offset + 4))
}
