// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Value decoded from a column in a CRIWARE `@UTF` metadata table.
public enum UTFValue: Sendable, Equatable {
    case uint8(UInt8)
    case int8(Int8)
    case uint16(UInt16)
    case int16(Int16)
    case uint32(UInt32)
    case int32(Int32)
    case uint64(UInt64)
    case int64(Int64)
    case float(Float)
    case double(Double)
    /// Raw 4-byte string offset entry (type `0x0A`), preserved verbatim matching upstream.
    case stringOffset(Data)
    /// Raw 8-byte data blob reference entry (type `0x0B`), preserved verbatim matching upstream.
    case dataBlob(Data)
    /// Column stored with `UTF_ZERO` (`0x10`) storage class.
    case zero
    /// Column stored with an unrecognized storage class (upstream `None`).
    case none

    /// Extracts an unsigned 64-bit integer if this value is a non-negative integer or `.zero`.
    public var uint64Value: UInt64? {
        switch self {
        case .uint8(let v): UInt64(v)
        case .int8(let v): v >= 0 ? UInt64(v) : nil
        case .uint16(let v): UInt64(v)
        case .int16(let v): v >= 0 ? UInt64(v) : nil
        case .uint32(let v): UInt64(v)
        case .int32(let v): v >= 0 ? UInt64(v) : nil
        case .uint64(let v): v
        case .int64(let v): v >= 0 ? UInt64(v) : nil
        case .zero: 0
        case .float, .double, .stringOffset, .dataBlob, .none: nil
        }
    }
}

/// Parser for CRIWARE `@UTF` metadata tables embedded in `.usm` stream headers.
public enum UTFTableReader {
    private static let magic: (UInt8, UInt8, UInt8, UInt8) = (0x40, 0x55, 0x54, 0x46) // "@UTF"
    private static let storageZero: UInt8 = 0x10
    private static let storageConstant: UInt8 = 0x30
    private static let storagePerRow: UInt8 = 0x50

    /// Parses the first row of an `@UTF` table from `payload`.
    public static func readFirstRow(from payload: Data) throws -> [String: UTFValue] {
        try payload.withUnsafeBytes { raw in
            try readFirstRow(from: raw)
        }
    }

    /// Parses the first row of an `@UTF` table from a raw byte buffer.
    public static func readFirstRow(from raw: UnsafeRawBufferPointer) throws -> [String: UTFValue] {
        guard raw.count >= 8 else {
            throw USMError.corruptVideoHeader
        }
        guard raw[0] == magic.0, raw[1] == magic.1, raw[2] == magic.2, raw[3] == magic.3 else {
            throw USMError.corruptVideoHeader
        }

        let tableSize = Int(readUInt32BE(raw, at: 4))
        guard tableSize >= 24, tableSize <= raw.count - 8 else {
            throw USMError.corruptVideoHeader
        }

        let table = UnsafeRawBufferPointer(rebasing: raw[8..<(8 + tableSize)])
        var rowAt = Int(readUInt16BE(table, at: 2))
        let stringsAt = Int(readUInt32BE(table, at: 4))
        let columnCount = Int(readUInt16BE(table, at: 16))
        guard columnCount <= (table.count - 24) / 5 else {
            throw USMError.corruptVideoHeader
        }

        var row: [String: UTFValue] = [:]
        row.reserveCapacity(columnCount)

        var at = 24
        for _ in 0..<columnCount {
            guard at <= table.count - 5 else {
                throw USMError.corruptVideoHeader
            }
            let flags = table[at]
            let relativeNameOffset = Int(readUInt32BE(table, at: at + 1))
            at += 5

            let typeCode = flags & 0x0F
            let storage = flags & 0xF0
            guard let fieldSize = typeByteWidth(typeCode) else {
                throw USMError.corruptVideoHeader
            }

            let value: UTFValue
            switch storage {
            case storageZero:
                value = .zero
            case storageConstant:
                value = try decodeValue(typeCode: typeCode, from: table, at: at, size: fieldSize)
                at += fieldSize
            case storagePerRow:
                value = try decodeValue(typeCode: typeCode, from: table, at: rowAt, size: fieldSize)
                rowAt += fieldSize
            default:
                value = .none
            }

            let (nameStart, nameOverflow) = stringsAt.addingReportingOverflow(relativeNameOffset)
            guard !nameOverflow, nameStart >= 0, nameStart < table.count else {
                throw USMError.corruptVideoHeader
            }

            var nameEnd = nameStart
            while nameEnd < table.count && table[nameEnd] != 0 {
                nameEnd += 1
            }
            guard nameEnd < table.count else {
                throw USMError.corruptVideoHeader
            }

            let nameSlice = UnsafeRawBufferPointer(rebasing: table[nameStart..<nameEnd])
            guard let name = String(bytes: nameSlice, encoding: .utf8) else {
                throw USMError.corruptVideoHeader
            }
            row[name] = value
        }

        return row
    }

    /// Reads the `nonce` column from the first `@SFV` chunk of a `.usm` file.
    ///
    /// Returns `nil` for pre-7.1 cutscenes (no `nonce` column or no `@SFV` chunk),
    /// or the 64-bit `nonce` for v7.1+ AES-128-CTR cutscenes.
    public static func videoNonce(at url: URL) throws -> UInt64? {
        let reader = try USMChunkReader(contentsOf: url)
        return try videoNonce(in: reader)
    }

    /// Reads the `nonce` column from the first `@SFV` chunk of an in-memory `.usm` buffer.
    public static func videoNonce(in data: Data) throws -> UInt64? {
        let reader = USMChunkReader(data: data)
        return try videoNonce(in: reader)
    }

    /// Reads the `nonce` column from the first `@SFV` chunk via `reader`.
    public static func videoNonce(in reader: USMChunkReader) throws -> UInt64? {
        var foundNonce: UInt64?
        try reader.forEachChunk { slice, payload in
            guard slice.header.signature == USMFormat.signatureSFV else {
                return true
            }
            let row = try readFirstRow(from: payload)
            if let nonceValue = row["nonce"] {
                guard let parsed = nonceValue.uint64Value else {
                    throw USMError.corruptVideoHeader
                }
                foundNonce = parsed
            }
            return false
        }
        return foundNonce
    }

    @inline(__always)
    private static func typeByteWidth(_ typeCode: UInt8) -> Int? {
        switch typeCode {
        case 0, 1: 1
        case 2, 3: 2
        case 4, 5, 8, 0xA: 4
        case 6, 7, 9, 0xB: 8
        default: nil
        }
    }

    private static func decodeValue(
        typeCode: UInt8,
        from table: UnsafeRawBufferPointer,
        at offset: Int,
        size: Int
    ) throws -> UTFValue {
        guard offset >= 0, size <= table.count - offset else {
            throw USMError.corruptVideoHeader
        }
        switch typeCode {
        case 0:
            return .uint8(table[offset])
        case 1:
            return .int8(Int8(bitPattern: table[offset]))
        case 2:
            return .uint16(readUInt16BE(table, at: offset))
        case 3:
            return .int16(Int16(bitPattern: readUInt16BE(table, at: offset)))
        case 4:
            return .uint32(readUInt32BE(table, at: offset))
        case 5:
            return .int32(Int32(bitPattern: readUInt32BE(table, at: offset)))
        case 6:
            return .uint64(readUInt64BE(table, at: offset))
        case 7:
            return .int64(Int64(bitPattern: readUInt64BE(table, at: offset)))
        case 8:
            return .float(Float(bitPattern: readUInt32BE(table, at: offset)))
        case 9:
            return .double(Double(bitPattern: readUInt64BE(table, at: offset)))
        case 0xA:
            return .stringOffset(Data(bytes: table.baseAddress!.advanced(by: offset), count: 4))
        case 0xB:
            return .dataBlob(Data(bytes: table.baseAddress!.advanced(by: offset), count: 8))
        default:
            throw USMError.corruptVideoHeader
        }
    }
}
