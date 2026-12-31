// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Mask retaining the lower 56 bits of a CRIWARE decryption key.
public let keyMask56: UInt64 = (1 << 56) - 1

/// Decryption key material for a cutscene stream.
///
/// - For pre-7.1 cutscenes, `combined` is the wrapped 56-bit filename + video key and `aesKey` is `nil`.
/// - For v7.1+ cutscenes, `combined` is the HCA `audioKey` (with no filename term) and `aesKey` is the 16-byte AES-128 key.
public struct DecryptionKey: Sendable, Hashable {
    public let combined: UInt64
    public let aesKey: Data?

    public init(combined: UInt64, aesKey: Data? = nil) {
        self.combined = combined
        self.aesKey = aesKey
    }

    /// Filenames whose pre-7.1 key derivation remaps to `"MDAQ001_OP"`.
    public static let filenameRemapTargets: Set<String> = [
        "MDAQ001_OPNew_Part1",
        "MDAQ001_OPNew_Part2_PlayerBoy",
        "MDAQ001_OPNew_Part2_PlayerGirl",
    ]

    /// Wraps a key value to the 56-bit key domain, mapping zero to `1 << 56`.
    @inline(__always)
    public static func wrapKey(_ value: UInt64) -> UInt64 {
        let masked = value & keyMask56
        return masked != 0 ? masked : (1 << 56)
    }

    /// Derives the 56-bit pre-7.1 filename key term from a cutscene stem.
    ///
    /// Computes `sum = ord(c) + 3 * sum` across Unicode scalars modulo `2^56`
    /// and applies ``wrapKey(_:)``, matching upstream `calculate_key_from_filename`.
    public static func calculateKeyFromFilename(_ stem: String) -> UInt64 {
        let effectiveName = filenameRemapTargets.contains(stem) ? "MDAQ001_OP" : stem
        var sum: UInt64 = 0
        for scalar in effectiveName.unicodeScalars {
            // (sum * 3 + scalar) mod 2^56 fits well inside UInt64 since 3 * 2^56 < 2^58.
            sum = (sum &* 3 &+ UInt64(scalar.value)) & keyMask56
        }
        return wrapKey(sum)
    }

    /// Combines a pre-7.1 `videoKey` with the filename key derived from `stem`.
    public static func legacyKey(videoKey: UInt64, stem: String) -> DecryptionKey {
        let filenameKey = calculateKeyFromFilename(stem)
        return DecryptionKey(combined: wrapKey(filenameKey &+ videoKey))
    }

    /// Extracts the catalog `videoKey` from a recovered pre-7.1 combined key and cutscene stem.
    public static func videoKey(fromCombined combined: UInt64, stem: String) -> UInt64 {
        let filenameKey = calculateKeyFromFilename(stem)
        return (combined &- filenameKey) & keyMask56
    }
}
