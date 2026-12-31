// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// ONNX `TensorProto.DataType` enum subset supported by ``ONNXInitializerReader``.
public enum ONNXTensorDataType: Int32, Sendable, Equatable {
    case float32 = 1
}

/// Decoded FP32 tensor initializer extracted from an ONNX `GraphProto`.
public struct ONNXTensor: Sendable, Equatable {
    public let name: String
    /// Tensor shape (`[]` for 0-D scalar tensors, whose `elementCount` is `1`).
    public let dims: [Int]
    public let dataType: ONNXTensorDataType
    /// Contiguous little-endian IEEE-754 FP32 bytes ready for `MPSGraph` constant buffers.
    public let rawData: Data

    public init(name: String, dims: [Int], dataType: ONNXTensorDataType = .float32, rawData: Data) {
        self.name = name
        self.dims = dims
        self.dataType = dataType
        self.rawData = rawData
    }

    /// Number of scalar elements represented by `dims` (`1` for empty `dims`).
    public var elementCount: Int {
        dims.reduce(1, *)
    }

    /// Decodes `rawData` into host-endian `[Float]` values.
    public var floatValues: [Float] {
        let count = rawData.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        return rawData.withUnsafeBytes { raw in
            var values = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let bits = readUInt32LE(raw, at: i * 4)
                values[i] = Float(bitPattern: bits)
            }
            return values
        }
    }
}

/// Zero-dependency pure-Swift protobuf wire parser for ONNX FP32 `TensorProto` initializers.
///
/// Reads `ModelProto.graph` (field 7) -> `GraphProto.initializer` (field 5) -> `TensorProto`
/// (`dims` field 1 packed/unpacked, `data_type` field 2, `float_data` field 4 packed/unpacked,
/// `name` field 8, and `raw_data` field 9) with strict bounds checking.
public enum ONNXInitializerReader {
    /// Reads all FP32 tensor initializers from an `.onnx` file on disk.
    public static func readInitializers(contentsOf url: URL) throws -> [ONNXTensor] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try readInitializers(from: data)
    }

    /// Reads all FP32 tensor initializers from raw `.onnx` bytes.
    public static func readInitializers(from data: Data) throws -> [ONNXTensor] {
        try data.withUnsafeBytes { raw in
            try parseModel(raw)
        }
    }

    /// Reads all FP32 tensor initializers indexed by tensor name.
    public static func readInitializerMap(contentsOf url: URL) throws -> [String: ONNXTensor] {
        let list = try readInitializers(contentsOf: url)
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(list.count)
        for tensor in list {
            map[tensor.name] = tensor
        }
        return map
    }

    private static func parseModel(_ raw: UnsafeRawBufferPointer) throws -> [ONNXTensor] {
        var cursor = ProtobufCursor(buffer: raw)
        var graphSlice: UnsafeRawBufferPointer?

        while !cursor.isAtEnd {
            let (fieldNumber, wireType) = try cursor.readTag()
            if fieldNumber == 7 && wireType == 2 {
                graphSlice = try cursor.readLengthDelimited()
            } else {
                try cursor.skipField(wireType: wireType)
            }
        }

        guard let graph = graphSlice else {
            throw ONNXError.missingGraph
        }
        return try parseGraph(graph)
    }

    private static func parseGraph(_ raw: UnsafeRawBufferPointer) throws -> [ONNXTensor] {
        var cursor = ProtobufCursor(buffer: raw)
        var tensors: [ONNXTensor] = []

        while !cursor.isAtEnd {
            let (fieldNumber, wireType) = try cursor.readTag()
            if fieldNumber == 5 && wireType == 2 {
                let tensorSlice = try cursor.readLengthDelimited()
                tensors.append(try parseTensor(tensorSlice))
            } else {
                try cursor.skipField(wireType: wireType)
            }
        }
        return tensors
    }

    private static func parseTensor(_ raw: UnsafeRawBufferPointer) throws -> ONNXTensor {
        var cursor = ProtobufCursor(buffer: raw)
        var rawDims: [Int64] = []
        var rawDataType: Int32 = 0
        var name = ""
        var rawDataSlice: UnsafeRawBufferPointer?
        var floatDataBytes = Data()
        var hasFloatData = false
        var invalidPackedFloatCount: Int?

        while !cursor.isAtEnd {
            let (fieldNumber, wireType) = try cursor.readTag()
            switch (fieldNumber, wireType) {
            case (1, 0): // unpacked dims (int64)
                rawDims.append(Int64(bitPattern: try cursor.readVarint()))
            case (1, 2): // packed dims (repeated int64)
                var packed = ProtobufCursor(buffer: try cursor.readLengthDelimited())
                while !packed.isAtEnd {
                    rawDims.append(Int64(bitPattern: try packed.readVarint()))
                }
            case (2, 0): // data_type (int32)
                rawDataType = Int32(truncatingIfNeeded: try cursor.readVarint())
            case (4, 5): // unpacked float_data (fixed32 little-endian)
                hasFloatData = true
                let bytes = try cursor.readFixed(4)
                floatDataBytes.append(bytes.bindMemory(to: UInt8.self))
            case (4, 2): // packed float_data (length-delimited little-endian float32s)
                hasFloatData = true
                let packedBytes = try cursor.readLengthDelimited()
                if packedBytes.count % 4 != 0 {
                    invalidPackedFloatCount = packedBytes.count
                } else {
                    floatDataBytes.append(packedBytes.bindMemory(to: UInt8.self))
                }
            case (8, 2): // name (UTF-8 string)
                let nameBytes = try cursor.readLengthDelimited()
                guard let decoded = String(bytes: nameBytes, encoding: .utf8) else {
                    throw ONNXError.invalidUTF8String
                }
                name = decoded
            case (9, 2): // raw_data (bytes)
                rawDataSlice = try cursor.readLengthDelimited()
            default:
                try cursor.skipField(wireType: wireType)
            }
        }

        var dims: [Int] = []
        dims.reserveCapacity(rawDims.count)
        for dimValue in rawDims {
            dims.append(try validateDimension(dimValue, tensorName: name))
        }

        guard let dataType = ONNXTensorDataType(rawValue: rawDataType) else {
            throw ONNXError.unsupportedDataType(rawType: rawDataType, tensorName: name)
        }

        var expectedElements = 1
        for dim in dims {
            let (product, overflow) = expectedElements.multipliedReportingOverflow(by: dim)
            guard !overflow else {
                throw ONNXError.invalidDimensions(tensorName: name)
            }
            expectedElements = product
        }

        if let badCount = invalidPackedFloatCount {
            throw ONNXError.elementCountMismatch(
                tensorName: name,
                expectedElements: expectedElements,
                actualByteCount: badCount
            )
        }

        let (expectedBytes, byteOverflow) = expectedElements.multipliedReportingOverflow(by: 4)
        guard !byteOverflow else {
            throw ONNXError.invalidDimensions(tensorName: name)
        }

        if let rawSlice = rawDataSlice, hasFloatData, !rawSlice.isEmpty && !floatDataBytes.isEmpty {
            throw ONNXError.ambiguousTensorPayload(tensorName: name)
        }

        let payload: Data
        if let rawSlice = rawDataSlice, !rawSlice.isEmpty {
            guard rawSlice.count == expectedBytes else {
                throw ONNXError.elementCountMismatch(
                    tensorName: name,
                    expectedElements: expectedElements,
                    actualByteCount: rawSlice.count
                )
            }
            payload = Data(bytes: rawSlice.baseAddress!, count: rawSlice.count)
        } else if hasFloatData && !floatDataBytes.isEmpty {
            guard floatDataBytes.count == expectedBytes else {
                throw ONNXError.elementCountMismatch(
                    tensorName: name,
                    expectedElements: expectedElements,
                    actualByteCount: floatDataBytes.count
                )
            }
            payload = floatDataBytes
        } else {
            guard expectedBytes == 0 else {
                throw ONNXError.elementCountMismatch(
                    tensorName: name,
                    expectedElements: expectedElements,
                    actualByteCount: 0
                )
            }
            payload = Data()
        }

        return ONNXTensor(name: name, dims: dims, dataType: dataType, rawData: payload)
    }

    @inline(__always)
    private static func validateDimension(_ value: Int64, tensorName: String) throws -> Int {
        guard value >= 0, let intVal = Int(exactly: value) else {
            throw ONNXError.invalidDimensions(tensorName: tensorName)
        }
        return intVal
    }
}

private struct ProtobufCursor {
    let buffer: UnsafeRawBufferPointer
    var offset: Int = 0

    @inline(__always)
    var isAtEnd: Bool {
        offset >= buffer.count
    }

    @inline(__always)
    mutating func readTag() throws -> (fieldNumber: UInt64, wireType: UInt8) {
        let tag = try readVarint()
        let wireType = UInt8(tag & 0x07)
        let fieldNumber = tag >> 3
        guard fieldNumber != 0 else {
            throw ONNXError.malformedVarint
        }
        return (fieldNumber, wireType)
    }

    @inline(__always)
    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0

        while true {
            guard offset < buffer.count else {
                throw ONNXError.truncatedData
            }
            let byte = buffer[offset]
            offset += 1

            if shift == 63 {
                // 10th byte may only carry bit 63 (0x00 or 0x01) with continuation bit clear.
                guard byte <= 0x01 else {
                    throw ONNXError.malformedVarint
                }
                result |= UInt64(byte) << 63
                return result
            }

            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }
    }

    @inline(__always)
    mutating func readFixed(_ count: Int) throws -> UnsafeRawBufferPointer {
        guard count <= buffer.count - offset else {
            throw ONNXError.truncatedData
        }
        let slice = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + count)])
        offset += count
        return slice
    }

    @inline(__always)
    mutating func readLengthDelimited() throws -> UnsafeRawBufferPointer {
        let rawLength = try readVarint()
        guard let length = Int(exactly: rawLength), length >= 0, length <= buffer.count - offset else {
            throw ONNXError.lengthOutOfBounds
        }
        let slice = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)])
        offset += length
        return slice
    }

    mutating func skipField(wireType: UInt8) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            _ = try readFixed(8)
        case 2:
            _ = try readLengthDelimited()
        case 5:
            _ = try readFixed(4)
        default:
            throw ONNXError.invalidWireType(wireType)
        }
    }
}
