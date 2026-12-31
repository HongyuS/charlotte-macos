// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Parsed 32-byte IVF container file header.
public struct IVFHeader: Sendable, Equatable {
    public let version: UInt16
    public let headerSize: UInt16
    public let fourCC: Data
    public let width: UInt16
    public let height: UInt16
    public let timebaseDenominator: UInt32
    public let timebaseNumerator: UInt32
    public let frameCount: UInt32
    public let unused: UInt32

    public init(
        version: UInt16,
        headerSize: UInt16,
        fourCC: Data,
        width: UInt16,
        height: UInt16,
        timebaseDenominator: UInt32,
        timebaseNumerator: UInt32,
        frameCount: UInt32,
        unused: UInt32
    ) {
        self.version = version
        self.headerSize = headerSize
        self.fourCC = fourCC
        self.width = width
        self.height = height
        self.timebaseDenominator = timebaseDenominator
        self.timebaseNumerator = timebaseNumerator
        self.frameCount = frameCount
        self.unused = unused
    }
}

/// Zero-copy packet descriptor indexing a single frame inside a memory-mapped IVF file.
public struct IVFPacketDescriptor: Sendable, Equatable {
    public let timestamp: UInt64
    /// Byte range of the frame payload inside ``IVFContainer/mappedData``.
    public let payloadRange: Range<Int>
    /// Whether this frame's leading VP9 byte indicates a keyframe.
    public let isKeyframe: Bool

    public init(timestamp: UInt64, payloadRange: Range<Int>, isKeyframe: Bool) {
        self.timestamp = timestamp
        self.payloadRange = payloadRange
        self.isKeyframe = isKeyframe
    }
}

/// Memory-mapped zero-copy IVF container parser.
///
/// Indexing packets records only `[IVFPacketDescriptor]` byte ranges into `mappedData`
/// so multi-gigabyte `.ivf` files are never duplicated in RAM.
public struct IVFContainer: Sendable {
    public static let headerSize = 32
    public static let packetHeaderSize = 12
    public static let magic = Data("DKIF".utf8)

    public let mappedData: Data
    public let header: IVFHeader
    public let packets: [IVFPacketDescriptor]

    /// Memory-maps and indexes an `.ivf` file on disk.
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: data)
    }

    /// Indexes an `.ivf` container from an in-memory or memory-mapped `Data` buffer.
    public init(data: Data) throws {
        guard data.count >= Self.headerSize else {
            throw IVFError.invalidHeader
        }

        let (parsedHeader, parsedPackets): (IVFHeader, [IVFPacketDescriptor]) = try data.withUnsafeBytes { raw in
            guard raw[0] == 0x44, raw[1] == 0x4B, raw[2] == 0x49, raw[3] == 0x46 else {
                throw IVFError.invalidHeader
            }

            let version = readUInt16LE(raw, at: 4)
            let declaredHeaderSize = readUInt16LE(raw, at: 6)
            guard Int(declaredHeaderSize) == Self.headerSize else {
                throw IVFError.invalidHeader
            }

            let fourCC = Data(bytes: raw.baseAddress!.advanced(by: 8), count: 4)
            let header = IVFHeader(
                version: version,
                headerSize: declaredHeaderSize,
                fourCC: fourCC,
                width: readUInt16LE(raw, at: 12),
                height: readUInt16LE(raw, at: 14),
                timebaseDenominator: readUInt32LE(raw, at: 16),
                timebaseNumerator: readUInt32LE(raw, at: 20),
                frameCount: readUInt32LE(raw, at: 24),
                unused: readUInt32LE(raw, at: 28)
            )

            var descriptors: [IVFPacketDescriptor] = []
            if header.frameCount > 0 && header.frameCount <= 1_000_000 {
                descriptors.reserveCapacity(Int(header.frameCount))
            }

            var at = Self.headerSize
            let total = raw.count
            while at < total {
                guard total - at >= Self.packetHeaderSize else {
                    throw IVFError.truncatedPacket(offset: at)
                }
                let size = Int(readUInt32LE(raw, at: at))
                let timestamp = readUInt64LE(raw, at: at + 4)
                let payloadStart = at + Self.packetHeaderSize
                guard size <= total - payloadStart else {
                    throw IVFError.truncatedPacket(offset: at)
                }
                let payloadEnd = payloadStart + size
                let keyframe = size > 0 && VP9FrameParser.isKeyframe(firstByte: raw[payloadStart])
                descriptors.append(
                    IVFPacketDescriptor(
                        timestamp: timestamp,
                        payloadRange: payloadStart..<payloadEnd,
                        isKeyframe: keyframe
                    )
                )
                at = payloadEnd
            }

            return (header, descriptors)
        }

        self.mappedData = data
        self.header = parsedHeader
        self.packets = parsedPackets
    }

    /// Returns a zero-copy `Data` slice referencing `packet`'s payload inside `mappedData`.
    public func payloadSlice(for packet: IVFPacketDescriptor) -> Data {
        let base = mappedData.startIndex
        return mappedData[(base + packet.payloadRange.lowerBound)..<(base + packet.payloadRange.upperBound)]
    }

    /// Computes the keyframe-bounded section surrounding `cardFrames`.
    ///
    /// Runs from the last keyframe at or before `cardFrames.lowerBound` to the first
    /// keyframe at or after `cardFrames.upperBound` (or the end of the stream).
    public func cardSection(for cardFrames: Range<Int>) throws -> Range<Int> {
        try Self.cardSection(packets: packets, cardFrames: cardFrames)
    }

    /// Computes the keyframe-bounded section surrounding `cardFrames` for any packet descriptor list.
    public static func cardSection(
        packets: [IVFPacketDescriptor],
        cardFrames: Range<Int>
    ) throws -> Range<Int> {
        guard !cardFrames.isEmpty,
              cardFrames.lowerBound >= 0,
              cardFrames.upperBound <= packets.count else {
            throw IVFError.invalidFrameRange
        }

        var startKeyframe: Int?
        for index in stride(from: cardFrames.lowerBound, through: 0, by: -1) {
            if packets[index].isKeyframe {
                startKeyframe = index
                break
            }
        }
        guard let start = startKeyframe else {
            throw IVFError.noLeadingKeyframe
        }

        var end = packets.count
        for index in cardFrames.upperBound..<packets.count {
            if packets[index].isKeyframe {
                end = index
                break
            }
        }
        return start..<end
    }
}

/// Zero-copy IVF packet splicer that streams packets directly from memory-mapped source files.
public enum IVFSplicer {
    /// Writes a new `.ivf` file at `outputURL` replacing `section` in `original` with `replacement`
    /// while preserving every original packet timestamp and without copying packet payloads into heap arrays.
    public static func splice(
        original: IVFContainer,
        replacement: IVFContainer,
        section: Range<Int>,
        outputURL: URL
    ) throws {
        try Task.checkCancellation()
        guard section.lowerBound >= 0, section.upperBound <= original.packets.count else {
            throw IVFError.invalidFrameRange
        }
        guard replacement.packets.count == section.count else {
            throw IVFError.replacementPacketCountMismatch(
                expected: section.count,
                actual: replacement.packets.count
            )
        }

        let writer = try BufferedFileWriter(url: outputURL)
        defer { writer.closeIgnoringErrors() }

        var packetHeaderBytes = [UInt8](repeating: 0, count: IVFContainer.packetHeaderSize)

        @inline(__always)
        func writePacket(
            payloadLength: Int,
            timestamp: UInt64,
            sourceRaw: UnsafeRawBufferPointer,
            range: Range<Int>
        ) throws {
            let sizeLE = UInt32(payloadLength).littleEndian
            let timeLE = timestamp.littleEndian
            withUnsafeBytes(of: sizeLE) { src in
                for i in 0..<4 { packetHeaderBytes[i] = src[i] }
            }
            withUnsafeBytes(of: timeLE) { src in
                for i in 0..<8 { packetHeaderBytes[4 + i] = src[i] }
            }
            try packetHeaderBytes.withUnsafeBytes { headerRaw in
                try writer.write(headerRaw)
            }
            if !range.isEmpty {
                let slice = UnsafeRawBufferPointer(rebasing: sourceRaw[range])
                try writer.write(slice)
            }
        }

        try original.mappedData.withUnsafeBytes { origRaw in
            try replacement.mappedData.withUnsafeBytes { replRaw in
                // Write the original 32-byte IVF header verbatim.
                let headerSlice = UnsafeRawBufferPointer(rebasing: origRaw[0..<IVFContainer.headerSize])
                try writer.write(headerSlice)

                let totalPackets = original.packets.count
                for index in 0..<totalPackets {
                    if index % 256 == 0 {
                        try Task.checkCancellation()
                    }
                    let origPacket = original.packets[index]
                    if section.contains(index) {
                        let replPacket = replacement.packets[index - section.lowerBound]
                        try writePacket(
                            payloadLength: replPacket.payloadRange.count,
                            timestamp: origPacket.timestamp,
                            sourceRaw: replRaw,
                            range: replPacket.payloadRange
                        )
                    } else {
                        try writePacket(
                            payloadLength: origPacket.payloadRange.count,
                            timestamp: origPacket.timestamp,
                            sourceRaw: origRaw,
                            range: origPacket.payloadRange
                        )
                    }
                }
            }
        }

        try Task.checkCancellation()
        try writer.flushAndClose()
    }
}
