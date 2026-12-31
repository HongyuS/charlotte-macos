// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Testing

@Suite("ONNX FP32 Initializer Reader")
struct ONNXTests {
    @Test
    func `Reads raw_data, packed and unpacked float_data, packed dims, and 0-D scalars`() throws {
        let kernelValues: [Float] = [1.0, -2.5, 0.25, 4.0, -0.125, 8.5]
        let packedFloatValues: [Float] = [0.5, -1.5, 2.25]
        let unpackedFloatValues: [Float] = [10.0, -20.0]
        let scalarValue: [Float] = [0.003921569]

        let modelBytes = makeONNXModelBytes(
            initializerProtos: [
                makeONNXTensorBytes(name: "kernel_0", dims: [2, 1, 1, 3], floats: kernelValues),
                makeONNXTensorBytes(
                    name: "bias_packed",
                    dims: [3],
                    floats: packedFloatValues,
                    packedDims: true,
                    useFloatDataField: true,
                    packedFloatData: true
                ),
                makeONNXTensorBytes(
                    name: "bias_unpacked",
                    dims: [2],
                    floats: unpackedFloatValues,
                    packedDims: false,
                    useFloatDataField: true,
                    packedFloatData: false
                ),
                makeONNXTensorBytes(name: "scalar_scale", dims: [], floats: scalarValue),
            ],
            includeUnknownFields: true
        )

        let tensors = try ONNXInitializerReader.readInitializers(from: modelBytes)
        try #require(tensors.count == 4)

        #expect(tensors[0].name == "kernel_0")
        #expect(tensors[0].dims == [2, 1, 1, 3])
        #expect(tensors[0].elementCount == 6)
        #expect(tensors[0].floatValues == kernelValues)

        #expect(tensors[1].name == "bias_packed")
        #expect(tensors[1].dims == [3])
        #expect(tensors[1].floatValues == packedFloatValues)

        #expect(tensors[2].name == "bias_unpacked")
        #expect(tensors[2].dims == [2])
        #expect(tensors[2].floatValues == unpackedFloatValues)

        #expect(tensors[3].name == "scalar_scale")
        #expect(tensors[3].dims.isEmpty)
        #expect(tensors[3].elementCount == 1)
        #expect(tensors[3].floatValues == scalarValue)
    }

    @Test
    func `Rejects missing graph, unsupported data type, negative dim, and mismatched payload size`() {
        // Missing graph (only ir_version = 11)
        let noGraph = encodeTag(fieldNumber: 1, wireType: 0) + encodeVarint(11)
        #expect(throws: ONNXError.missingGraph) {
            _ = try ONNXInitializerReader.readInitializers(from: noGraph)
        }

        // Unsupported data_type = 10 (FLOAT16)
        let fp16Model = makeONNXModelBytes(initializerProtos: [
            makeONNXTensorBytes(name: "half_w", dims: [2], dataType: 10, floats: [1, 2]),
        ])
        #expect(throws: ONNXError.unsupportedDataType(rawType: 10, tensorName: "half_w")) {
            _ = try ONNXInitializerReader.readInitializers(from: fp16Model)
        }

        // Negative dimension
        let negDimModel = makeONNXModelBytes(initializerProtos: [
            makeONNXTensorBytes(name: "bad_dim", dims: [-1, 4], floats: [1, 2, 3, 4]),
        ])
        #expect(throws: ONNXError.invalidDimensions(tensorName: "bad_dim")) {
            _ = try ONNXInitializerReader.readInitializers(from: negDimModel)
        }

        // Mismatched byte length
        let wrongCountModel = makeONNXModelBytes(initializerProtos: [
            makeONNXTensorBytes(name: "short_w", dims: [4], floats: [1.0, 2.0]),
        ])
        #expect(throws: ONNXError.elementCountMismatch(tensorName: "short_w", expectedElements: 4, actualByteCount: 8)) {
            _ = try ONNXInitializerReader.readInitializers(from: wrongCountModel)
        }
    }

    @Test
    func `Rejects malformed wire types, truncated varints, and out-of-bounds lengths`() {
        // Wire type 3 (deprecated start-group)
        let badWire = encodeTag(fieldNumber: 1, wireType: 3)
        #expect(throws: ONNXError.invalidWireType(3)) {
            _ = try ONNXInitializerReader.readInitializers(from: badWire)
        }

        // Truncated varint (continuation bit set on final byte)
        let truncatedVarint = Data([0x08, 0x80])
        #expect(throws: ONNXError.truncatedData) {
            _ = try ONNXInitializerReader.readInitializers(from: truncatedVarint)
        }

        // Overlong varint (> 64 bits: 10th byte = 0x02)
        var overlong = encodeTag(fieldNumber: 1, wireType: 0)
        overlong.append(contentsOf: [UInt8](repeating: 0x80, count: 9))
        overlong.append(0x02)
        #expect(throws: ONNXError.malformedVarint) {
            _ = try ONNXInitializerReader.readInitializers(from: overlong)
        }

        // Length-delimited payload declaring 9999 bytes in a 4-byte buffer
        let oobLength = encodeTag(fieldNumber: 7, wireType: 2) + encodeVarint(9999) + Data([1, 2])
        #expect(throws: ONNXError.lengthOutOfBounds) {
            _ = try ONNXInitializerReader.readInitializers(from: oobLength)
        }
    }

    @Test
    func `Handles zero-element tensor and rejects invalid UTF-8 tensor names`() throws {
        let zeroModel = makeONNXModelBytes(initializerProtos: [
            makeONNXTensorBytes(name: "empty_tensor", dims: [0, 4], floats: []),
        ])
        let tensors = try ONNXInitializerReader.readInitializers(from: zeroModel)
        try #require(tensors.count == 1)
        #expect(tensors[0].elementCount == 0)
        #expect(tensors[0].rawData.isEmpty)
        #expect(tensors[0].floatValues.isEmpty)

        var badNameTensor = Data()
        badNameTensor.append(encodeTag(fieldNumber: 2, wireType: 0))
        badNameTensor.append(encodeVarint(1))
        badNameTensor.append(encodeLengthDelimited(fieldNumber: 8, payload: Data([0xFF, 0xFE])))
        let badNameModel = makeONNXModelBytes(initializerProtos: [badNameTensor])
        #expect(throws: ONNXError.invalidUTF8String) {
            _ = try ONNXInitializerReader.readInitializers(from: badNameModel)
        }
    }

    @Test
    func `Empty raw_data field falls through to valid float_data`() throws {
        var tensor = makeONNXTensorBytes(
            name: "empty_raw_with_floats",
            dims: [2],
            floats: [1.5, -3.25],
            useFloatDataField: true,
            packedFloatData: true
        )
        // Append an empty field 9 (raw_data = 0 bytes) alongside valid float_data.
        tensor.append(encodeLengthDelimited(fieldNumber: 9, payload: Data()))

        let model = makeONNXModelBytes(initializerProtos: [tensor])
        let tensors = try ONNXInitializerReader.readInitializers(from: model)
        try #require(tensors.count == 1)
        #expect(tensors[0].name == "empty_raw_with_floats")
        #expect(tensors[0].floatValues == [1.5, -3.25])
    }

    @Test
    func `Rejects ambiguous tensor containing both raw_data and float_data`() {
        var tensor = makeONNXTensorBytes(name: "both", dims: [1], floats: [1.0], useFloatDataField: false)
        tensor.append(encodeTag(fieldNumber: 4, wireType: 5))
        tensor.append(encodeFloatLE(1.0))

        let model = makeONNXModelBytes(initializerProtos: [tensor])
        #expect(throws: ONNXError.ambiguousTensorPayload(tensorName: "both")) {
            _ = try ONNXInitializerReader.readInitializers(from: model)
        }
    }
}
