// SPDX-License-Identifier: GPL-3.0-only

import CharlotteGPU
import CharlotteMedia
import Foundation

enum SyntheticArtCNNFactory {
    /// Builds a valid 56-tensor ArtCNN_R8F64 weight map acting as an exact 2× identity upscaler
    /// (zero residual trunk, passthrough stem + head) for deterministic color-range & layout tests.
    static func makeIdentityInitializers() -> [String: ONNXTensor] {
        var map: [String: ONNXTensor] = [:]

        // Conv_0: [64, 1, 3, 3] -> channel 0 copies input center tap (1, 1)
        var w0 = [Float](repeating: 0, count: 64 * 1 * 3 * 3)
        w0[0 * 9 + 4] = 1.0
        map["kernel_oih_0"] = makeTensor(name: "kernel_oih_0", dims: [64, 1, 3, 3], values: w0)
        map["const_1"] = makeTensor(name: "const_1", dims: [64], values: [Float](repeating: 0, count: 64))

        // Layers 1...25: [64, 64, 3, 3] all zeros -> residual trunk contributes 0, global skip keeps c0
        let zeroW = [Float](repeating: 0, count: 64 * 64 * 3 * 3)
        let zeroB = [Float](repeating: 0, count: 64)
        for i in 1...25 {
            map["kernel_oih_\(i)"] = makeTensor(name: "kernel_oih_\(i)", dims: [64, 64, 3, 3], values: zeroW)
            map["const_\(2 * i + 1)"] = makeTensor(name: "const_\(2 * i + 1)", dims: [64], values: zeroB)
        }

        // Conv_26: [4, 64, 3, 3] -> all 4 DCR subpixels copy feature channel 0 center tap (1, 1)
        var w26 = [Float](repeating: 0, count: 4 * 64 * 3 * 3)
        for outC in 0..<4 {
            w26[outC * (64 * 9) + 0 * 9 + 4] = 1.0
        }
        map["kernel_oih_26"] = makeTensor(name: "kernel_oih_26", dims: [4, 64, 3, 3], values: w26)
        map["const_53"] = makeTensor(name: "const_53", dims: [4], values: [Float](repeating: 0, count: 4))

        map["const_54"] = makeTensor(name: "const_54", dims: [], values: [0.0])
        map["const_55"] = makeTensor(name: "const_55", dims: [], values: [1.0])
        return map
    }

    /// Builds a valid 56-tensor ArtCNN_R8F64 weight map with non-zero spatial 3×3 coupling across ALL
    /// 27 convolutional layers so the effective receptive field spans the full 27-pixel radius.
    static func makeCoupled27LayerInitializers() -> [String: ONNXTensor] {
        var map: [String: ONNXTensor] = [:]

        // Stem: 3x3 box-like filter across first 4 channels
        var w0 = [Float](repeating: 0, count: 64 * 1 * 3 * 3)
        for outC in 0..<4 {
            for k in 0..<9 {
                w0[outC * 9 + k] = (k == 4) ? 0.6 : 0.05
            }
        }
        map["kernel_oih_0"] = makeTensor(name: "kernel_oih_0", dims: [64, 1, 3, 3], values: w0)
        map["const_1"] = makeTensor(name: "const_1", dims: [64], values: [Float](repeating: 0.01, count: 64))

        // 25 middle convs: gentle symmetric spatial mixing across channels 0..<4 so every layer
        // expands the spatial receptive field by +1 pixel without exploding activations.
        for i in 1...25 {
            var w = [Float](repeating: 0, count: 64 * 64 * 3 * 3)
            for c in 0..<4 {
                let inC = (c + i) % 4
                let base = (c * 64 + inC) * 9
                for k in 0..<9 {
                    w[base + k] = (k == 4) ? 0.10 : 0.04
                }
            }
            map["kernel_oih_\(i)"] = makeTensor(name: "kernel_oih_\(i)", dims: [64, 64, 3, 3], values: w)
            map["const_\(2 * i + 1)"] = makeTensor(name: "const_\(2 * i + 1)", dims: [64], values: [Float](repeating: 0, count: 64))
        }

        // Head: projects channels 0..<4 into the 4 DCR subpixels with distinct slight spatial offsets
        var w26 = [Float](repeating: 0, count: 4 * 64 * 3 * 3)
        for outC in 0..<4 {
            let base = (outC * 64 + outC) * 9
            w26[base + 4] = 0.5
            w26[base + ((outC * 2 + 1) % 9)] = 0.1
        }
        map["kernel_oih_26"] = makeTensor(name: "kernel_oih_26", dims: [4, 64, 3, 3], values: w26)
        map["const_53"] = makeTensor(name: "const_53", dims: [4], values: [Float](repeating: 0.02, count: 4))

        map["const_54"] = makeTensor(name: "const_54", dims: [], values: [0.0])
        map["const_55"] = makeTensor(name: "const_55", dims: [], values: [1.0])
        return map
    }

    static func makeTensor(name: String, dims: [Int], values: [Float]) -> ONNXTensor {
        var raw = Data(count: values.count * 4)
        raw.withUnsafeMutableBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            for i in 0..<values.count {
                let bits = values[i].bitPattern
                bytes[4 * i] = UInt8(bits & 0xFF)
                bytes[4 * i + 1] = UInt8((bits >> 8) & 0xFF)
                bytes[4 * i + 2] = UInt8((bits >> 16) & 0xFF)
                bytes[4 * i + 3] = UInt8((bits >> 24) & 0xFF)
            }
        }
        return ONNXTensor(name: name, dims: dims, dataType: .float32, rawData: raw)
    }

    /// Encodes a dictionary of FP32 ``ONNXTensor``s into valid ONNX `ModelProto` protobuf wire bytes
    /// so `ArtCNNUpscaler(context:modelData:)` can be tested end-to-end via `ONNXInitializerReader`
    /// without committing any binary `.onnx` files.
    static func encodeONNXModelData(initializers: [String: ONNXTensor]) -> Data {
        func appendVarint(_ value: UInt64, to data: inout Data) {
            var v = value
            while true {
                if v < 0x80 {
                    data.append(UInt8(v))
                    break
                } else {
                    data.append(UInt8((v & 0x7F) | 0x80))
                    v >>= 7
                }
            }
        }
        func appendLengthDelimited(fieldNumber: UInt64, payload: Data, to data: inout Data) {
            appendVarint((fieldNumber << 3) | 2, to: &data)
            appendVarint(UInt64(payload.count), to: &data)
            data.append(payload)
        }

        var graphBytes = Data()
        for key in initializers.keys.sorted() {
            guard let tensor = initializers[key] else { continue }
            var tensorBytes = Data()
            // Field 1: dims (unpacked int64 varints)
            for dim in tensor.dims {
                appendVarint((1 << 3) | 0, to: &tensorBytes)
                appendVarint(UInt64(dim), to: &tensorBytes)
            }
            // Field 2: data_type = FLOAT (1)
            appendVarint((2 << 3) | 0, to: &tensorBytes)
            appendVarint(1, to: &tensorBytes)
            // Field 8: name (UTF-8)
            appendLengthDelimited(fieldNumber: 8, payload: Data(tensor.name.utf8), to: &tensorBytes)
            // Field 9: raw_data (little-endian FP32 bytes)
            appendLengthDelimited(fieldNumber: 9, payload: tensor.rawData, to: &tensorBytes)

            // GraphProto.initializer (field 5)
            appendLengthDelimited(fieldNumber: 5, payload: tensorBytes, to: &graphBytes)
        }

        // ModelProto.graph (field 7)
        var modelBytes = Data()
        appendLengthDelimited(fieldNumber: 7, payload: graphBytes, to: &modelBytes)
        return modelBytes
    }

    /// Generates a deterministic high-contrast diagonal + gradient pattern in `[0, 1]`.
    static func makeHighContrastLuma(width: Int, height: Int) -> [Float] {
        var img = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let fy = Float(y) / Float(max(1, height - 1))
            for x in 0..<width {
                let fx = Float(x) / Float(max(1, width - 1))
                var v = 0.45 * fy + 0.25 * sin(14.0 * fx) * cos(11.0 * fy) + 0.25
                if ((x / 7) + (y / 5)) % 3 == 0 {
                    v = v * 0.2 + 0.72
                }
                img[y * width + x] = min(max(v, 0.0), 1.0)
            }
        }
        return img
    }
}
