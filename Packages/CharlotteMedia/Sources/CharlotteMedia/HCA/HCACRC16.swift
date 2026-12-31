// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// CRIWARE HCA CRC-16 calculator (polynomial `0x8005`, unreflected, zero initial value).
///
/// Check value for ASCII `"123456789"` is `0xFEE8`.
public enum HCACRC16 {
    public static let polynomial: UInt16 = 0x8005

    /// Precomputed 256-entry CRC-16 lookup table.
    public static let table: [UInt16] = {
        var result = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ polynomial
                } else {
                    crc = crc << 1
                }
            }
            result[i] = crc
        }
        return result
    }()

    /// Computes the CRC-16 checksum over a raw byte buffer.
    @inline(__always)
    public static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt16 {
        var crc: UInt16 = 0
        table.withUnsafeBufferPointer { lut in
            for byte in bytes {
                let index = Int((crc >> 8) ^ UInt16(byte))
                crc = (crc << 8) ^ lut[index]
            }
        }
        return crc
    }

    /// Computes the CRC-16 checksum over `Data`.
    public static func checksum(_ data: Data) -> UInt16 {
        data.withUnsafeBytes { checksum($0) }
    }

    /// Computes the CRC-16 checksum over a byte array slice.
    public static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        bytes.withUnsafeBytes { checksum($0) }
    }

    /// Computes the CRC-16 checksum over a byte array.
    public static func checksum(_ bytes: [UInt8]) -> UInt16 {
        bytes.withUnsafeBytes { checksum($0) }
    }
}
