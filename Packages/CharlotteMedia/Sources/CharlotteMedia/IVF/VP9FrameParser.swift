// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// VP9 uncompressed header and superframe index utilities.
public enum VP9FrameParser {
    /// Returns whether the leading byte of a VP9 frame indicates a keyframe.
    ///
    /// In a VP9 uncompressed header, bits 7..4 hold the frame marker and profile;
    /// bit 3 (`0b1000`) is `show_existing_frame` and bit 2 (`0b0100`) is `frame_type`
    /// (`0` = keyframe, `1` = inter frame). Both must be zero for a decodable keyframe.
    @inline(__always)
    public static func isKeyframe(firstByte: UInt8) -> Bool {
        (firstByte & 0b1100) == 0
    }

    /// Returns whether `frame` begins with a VP9 keyframe header byte.
    @inline(__always)
    public static func isKeyframe(_ frame: Data) -> Bool {
        guard let first = frame.first else { return false }
        return isKeyframe(firstByte: first)
    }

    /// Validates whether `frame` terminates in a well-formed VP9 superframe index.
    ///
    /// A VP9 superframe index repeats its marker byte (`0b110_SS_FFF`) at both ends
    /// and lists `frames = (marker & 7) + 1` little-endian frame sizes of
    /// `sizeBytes = ((marker >> 3) & 3) + 1` bytes each whose sum equals
    /// `frame.count - (2 + sizeBytes * frames)`.
    public static func endsInSuperframeIndex(_ frame: Data) -> Bool {
        frame.withUnsafeBytes { endsInSuperframeIndex($0) }
    }

    /// Validates whether a raw byte slice terminates in a well-formed VP9 superframe index.
    public static func endsInSuperframeIndex(_ frame: UnsafeRawBufferPointer) -> Bool {
        let count = frame.count
        guard count >= 3 else { return false }

        let marker = frame[count - 1]
        guard (marker & 0xE0) == 0xC0 else {
            return false
        }

        let sizeBytes = Int((marker >> 3) & 3) + 1
        let frameCount = Int(marker & 7) + 1
        let indexSize = 2 + sizeBytes * frameCount
        guard indexSize <= count, frame[count - indexSize] == marker else {
            return false
        }

        let sizesStart = count - indexSize + 1
        var totalSize: UInt64 = 0
        for i in 0..<frameCount {
            let entryStart = sizesStart + i * sizeBytes
            var entrySize: UInt64 = 0
            for b in 0..<sizeBytes {
                entrySize |= UInt64(frame[entryStart + b]) << (b * 8)
            }
            totalSize &+= entrySize
        }

        return totalSize == UInt64(count - indexSize)
    }
}

/// Sampled `@SFV` video frame from a v7.1+ stream-cipher `.usm` file used for AES key verification.
public struct USMStreamSampleFrame: Sendable, Equatable {
    public let frameTime: UInt32
    public let payload: Data
    public let frameRange: Range<Int>

    public init(frameTime: UInt32, payload: Data, frameRange: Range<Int>) {
        self.frameTime = frameTime
        self.payload = payload
        self.frameRange = frameRange
    }
}

/// Matches candidate v7.1+ AES-128 keys against `.usm` video payloads using VP9 superframe index validation.
public enum VP9SuperframeMatcher {
    /// Extracts up to `maxInspectChunks` `@SFV` data frames whose ends lie past the clear prefix (`0x40`).
    ///
    /// Frames that end within the unencrypted leading `0x40` bytes are skipped because their
    /// superframe index would pass under any key.
    public static func sampleFrames(
        from usmURL: URL,
        maxInspectChunks: Int = 300
    ) throws -> [USMStreamSampleFrame] {
        let reader = try USMChunkReader(contentsOf: usmURL)
        return try sampleFrames(from: reader, maxInspectChunks: maxInspectChunks)
    }

    /// Extracts candidate stream frames from an already-mapped ``USMChunkReader``.
    public static func sampleFrames(
        from reader: USMChunkReader,
        maxInspectChunks: Int = 300
    ) throws -> [USMStreamSampleFrame] {
        var samples: [USMStreamSampleFrame] = []
        var videoChunkIndex = 0

        try reader.forEachChunk { slice, payload in
            guard slice.header.signature == USMFormat.signatureSFV && slice.header.isData else {
                return true
            }
            if videoChunkIndex >= maxInspectChunks {
                return false
            }

            let ivfHeaderSkip = (videoChunkIndex == 0) ? IVFContainer.headerSize : 0
            videoChunkIndex += 1

            let frameStart = ivfHeaderSkip + IVFContainer.packetHeaderSize
            guard payload.count >= frameStart else {
                return true
            }

            let frameSize = Int(readUInt32LE(payload, at: ivfHeaderSkip))
            let frameEnd = frameStart + frameSize
            guard frameEnd > USMFormat.maskStart, frameEnd <= payload.count else {
                return true
            }

            let payloadCopy = Data(bytes: payload.baseAddress!, count: payload.count)
            samples.append(
                USMStreamSampleFrame(
                    frameTime: slice.header.frameTime,
                    payload: payloadCopy,
                    frameRange: frameStart..<frameEnd
                )
            )
            return true
        }

        return samples
    }

    /// Tests whether `aesKey` decrypts at least `requiredMatches` VP9 superframe indices in `sample`.
    public static func matchesAESKey(
        sample: [USMStreamSampleFrame],
        nonce: UInt64,
        aesKey: Data,
        requiredMatches: Int = 3
    ) throws -> Bool {
        guard requiredMatches > 0 else { return true }
        var passed = 0
        var scratch: [UInt8] = []

        for frame in sample {
            scratch.removeAll(keepingCapacity: true)
            scratch.append(contentsOf: frame.payload)
            try USMVideoCipher.decryptStream(
                &scratch,
                aesKey: aesKey,
                nonce: nonce,
                frameTime: frame.frameTime
            )
            let isSuperframe = scratch.withUnsafeBytes { raw in
                let slice = UnsafeRawBufferPointer(rebasing: raw[frame.frameRange])
                return VP9FrameParser.endsInSuperframeIndex(slice)
            }
            if isSuperframe {
                passed += 1
                if passed >= requiredMatches {
                    return true
                }
            }
        }
        return false
    }
}

@inline(__always)
internal func readUInt16LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
    UInt16(buffer[offset]) | (UInt16(buffer[offset + 1]) << 8)
}

@inline(__always)
internal func readUInt32LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
    UInt32(buffer[offset])
        | (UInt32(buffer[offset + 1]) << 8)
        | (UInt32(buffer[offset + 2]) << 16)
        | (UInt32(buffer[offset + 3]) << 24)
}

@inline(__always)
internal func readUInt64LE(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
    UInt64(readUInt32LE(buffer, at: offset))
        | (UInt64(readUInt32LE(buffer, at: offset + 4)) << 32)
}
