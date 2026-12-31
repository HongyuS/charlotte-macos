// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors raised while reading, validating, or splicing IVF / VP9 streams.
public enum IVFError: Error, Sendable, Equatable {
    /// File is shorter than the 32-byte IVF file header or lacks the `DKIF` signature.
    case invalidHeader
    /// A 12-byte packet header or its declared payload extends past the end of the file.
    case truncatedPacket(offset: Int)
    /// The requested frame range is empty or exceeds the container's packet count.
    case invalidFrameRange
    /// No VP9 keyframe exists at or before the start of the requested card range.
    case noLeadingKeyframe
    /// The replacement IVF stream packet count does not match the target section's packet count.
    case replacementPacketCountMismatch(expected: Int, actual: Int)
}
