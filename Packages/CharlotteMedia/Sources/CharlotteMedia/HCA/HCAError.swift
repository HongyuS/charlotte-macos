// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors raised while parsing, decrypting, or saving CRIWARE `.hca` audio files.
public enum HCAError: Error, Sendable, Equatable {
    /// The HCA header is missing the `HCA\0` signature, truncated, or structurally invalid.
    case corruptHeader
    /// The mandatory `fmt\0` header chunk is missing.
    case missingFmtChunk
    /// Neither a `comp` nor `dec\0` compression descriptor chunk is present.
    case missingCompChunk
    /// The HCA header declared a block size of zero.
    case zeroBlockSize
    /// The `ciph` chunk declared an unsupported cipher type (only `0` and `0x38` are supported).
    case invalidCipherType(UInt16)
}
