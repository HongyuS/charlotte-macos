// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors raised while parsing ONNX `ModelProto` / `GraphProto` / `TensorProto` initializers.
public enum ONNXError: Error, Sendable, Equatable {
    /// A varint or fixed-width field ended unexpectedly before completion.
    case truncatedData
    /// A protobuf varint exceeded 64 bits (more than 10 bytes or overflow in bit 64).
    case malformedVarint
    /// Encountered an unsupported or deprecated protobuf wire type (only 0, 1, 2, 5 are valid).
    case invalidWireType(UInt8)
    /// A length-delimited field declared a length extending past its enclosing message boundary.
    case lengthOutOfBounds
    /// A `ModelProto` contained no `graph` (field 7).
    case missingGraph
    /// A `TensorProto` string field contained invalid UTF-8 bytes.
    case invalidUTF8String
    /// A `TensorProto` declared a negative dimension or dimensions whose product overflows `Int`.
    case invalidDimensions(tensorName: String)
    /// A `TensorProto` declared a `data_type` other than `FLOAT` (`1`).
    case unsupportedDataType(rawType: Int32, tensorName: String)
    /// A `TensorProto` provided both `raw_data` and `float_data`.
    case ambiguousTensorPayload(tensorName: String)
    /// A `TensorProto`'s byte payload length is not divisible by 4 or disagrees with `dims`.
    case elementCountMismatch(tensorName: String, expectedElements: Int, actualByteCount: Int)
}
