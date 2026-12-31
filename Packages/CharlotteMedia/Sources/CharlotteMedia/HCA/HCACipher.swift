// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Substitution table generator for CRIWARE HCA cipher type `0x38` (56-bit key).
public enum HCACipher {
    /// Generates a 16-entry nibble permutation table from one seed byte.
    public static func createTable56(_ seed: UInt8) -> [UInt8] {
        var table = [UInt8](repeating: 0, count: 16)
        let mul = ((seed & 1) << 3) | 5
        let add = (seed & 0x0E) | 1
        var key = seed >> 4

        for i in 0..<16 {
            key = (key &* mul &+ add) & 0x0F
            table[i] = key
        }
        return table
    }

    /// Builds the 256-byte HCA cipher `0x38` byte-substitution table from a 56-bit key.
    public static func buildTable(for key: UInt64) -> [UInt8] {
        let decremented = (key &- 1) & keyMask56
        let t1: [UInt8] = [
            UInt8(truncatingIfNeeded: decremented),
            UInt8(truncatingIfNeeded: decremented >> 8),
            UInt8(truncatingIfNeeded: decremented >> 16),
            UInt8(truncatingIfNeeded: decremented >> 24),
            UInt8(truncatingIfNeeded: decremented >> 32),
            UInt8(truncatingIfNeeded: decremented >> 40),
            UInt8(truncatingIfNeeded: decremented >> 48),
        ]

        let t2: [UInt8] = [
            t1[1],
            t1[1] ^ t1[6],
            t1[2] ^ t1[3],
            t1[2],
            t1[2] ^ t1[1],
            t1[3] ^ t1[4],
            t1[3],
            t1[3] ^ t1[2],
            t1[4] ^ t1[5],
            t1[4],
            t1[4] ^ t1[3],
            t1[5] ^ t1[6],
            t1[5],
            t1[5] ^ t1[4],
            t1[6] ^ t1[1],
            t1[6],
        ]

        var t3 = [UInt8](repeating: 0, count: 256)
        let t31 = createTable56(t1[0])
        for i in 0..<16 {
            let t32 = createTable56(t2[i])
            let highNibble = t31[i] << 4
            let rowBase = i * 16
            for j in 0..<16 {
                t3[rowBase + j] = highNibble | t32[j]
            }
        }

        var table = [UInt8](repeating: 0, count: 256)
        var tableIndex = 1
        var v: UInt8 = 0
        for _ in 0..<256 {
            v = v &+ 0x11
            let a = t3[Int(v)]
            if a != 0 && a != 0xFF {
                table[tableIndex] = a
                tableIndex += 1
            }
        }

        table[0] = 0
        table[0xFF] = 0xFF
        return table
    }
}
