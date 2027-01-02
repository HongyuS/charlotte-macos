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

    /// Builds a valid ArtCNN R-series luma doubler weight map for arbitrary `(blocks, channels)`
    /// (e.g. `blocks: 16, channels: 96` for 51-layer `R16F96`) with non-decaying spatial 3×3 coupling
    /// across ALL `3 * blocks + 3` layers so the effective receptive field truly reaches radius `3 * blocks + 3`.
    static func makeCoupledLumaInitializers(blocks: Int, channels: Int) -> [String: ONNXTensor] {
        let convCount = 3 * blocks + 3
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(convCount * 2 + 2)

        // Stem: copy input into channels 0..<4 with a 1px directional shift per channel.
        var w0 = [Float](repeating: 0, count: channels * 1 * 3 * 3)
        let dirTaps = [3, 5, 1, 7] // left, right, up, down
        for outC in 0..<min(4, channels) {
            w0[outC * 9 + 4] = 0.5
            w0[outC * 9 + dirTaps[outC]] = 0.5
        }
        map["kernel_oih_0"] = makeTensor(name: "kernel_oih_0", dims: [channels, 1, 3, 3], values: w0)
        map["const_1"] = makeTensor(name: "const_1", dims: [channels], values: [Float](repeating: 0.0, count: channels))

        // Residual blocks: each block applies 3 directional 3x3 convs.
        // Conv1 & Conv2 shift along each channel's direction with slight gain to counter SiLU attenuation;
        // Conv3 applies a zero-DC directional step (`+s` shifted, `-s` center) so activations stay bounded in [0, 1]
        // while high-contrast features propagate outward across all 51 layers without vanishing!
        for b in 0..<blocks {
            for sub in 0..<3 {
                let i = 1 + 3 * b + sub
                var w = [Float](repeating: 0, count: channels * channels * 3 * 3)
                for c in 0..<min(4, channels) {
                    let base = (c * channels + c) * 9
                    let tap = dirTaps[c]
                    if sub < 2 {
                        w[base + tap] = 1.15
                        w[base + 4] = 0.10
                    } else {
                        w[base + tap] = 0.35
                        w[base + 4] = -0.35
                    }
                }
                map["kernel_oih_\(i)"] = makeTensor(name: "kernel_oih_\(i)", dims: [channels, channels, 3, 3], values: w)
                map["const_\(2 * i + 1)"] = makeTensor(name: "const_\(2 * i + 1)", dims: [channels], values: [Float](repeating: 0, count: channels))
            }
        }

        // Global skip conv: directional 1px propagation before adding back to stem c0.
        let globalIdx = 3 * blocks + 1
        var wGlobal = [Float](repeating: 0, count: channels * channels * 3 * 3)
        for c in 0..<min(4, channels) {
            let base = (c * channels + c) * 9
            wGlobal[base + dirTaps[c]] = 0.45
            wGlobal[base + 4] = 0.05
        }
        map["kernel_oih_\(globalIdx)"] = makeTensor(name: "kernel_oih_\(globalIdx)", dims: [channels, channels, 3, 3], values: wGlobal)
        map["const_\(2 * globalIdx + 1)"] = makeTensor(name: "const_\(2 * globalIdx + 1)", dims: [channels], values: [Float](repeating: 0, count: channels))

        let headIdx = convCount - 1
        var wHead = [Float](repeating: 0, count: 4 * channels * 3 * 3)
        for outC in 0..<4 {
            let base = (outC * channels + outC) * 9
            wHead[base + 4] = 0.40
            wHead[base + dirTaps[outC]] = 0.25
        }
        map["kernel_oih_\(headIdx)"] = makeTensor(name: "kernel_oih_\(headIdx)", dims: [4, channels, 3, 3], values: wHead)
        map["const_\(2 * headIdx + 1)"] = makeTensor(name: "const_\(2 * headIdx + 1)", dims: [4], values: [Float](repeating: 0.05, count: 4))

        map["const_\(2 * convCount)"] = makeTensor(name: "const_\(2 * convCount)", dims: [], values: [0.0])
        map["const_\(2 * convCount + 1)"] = makeTensor(name: "const_\(2 * convCount + 1)", dims: [], values: [1.0])
        return map
    }

    /// Builds a valid 3->2 chroma reconstructor weight map (`ArtCNN_R8F64_Chroma` topology) acting as
    /// an exact identity passthrough on channels `[Cb, Cr]` (input indices 1 and 2).
    static func makeIdentityChromaInitializers(blocks: Int = 8, channels: Int = 64) -> [String: ONNXTensor] {
        let convCount = 3 * blocks + 3
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(convCount * 2 + 2)

        // Conv_0: [F, 3, 3, 3] -> feature 0 copies input ch 1 (Cb), feature 1 copies input ch 2 (Cr).
        var w0 = [Float](repeating: 0, count: channels * 3 * 3 * 3)
        w0[(0 * 3 + 1) * 9 + 4] = 1.0
        w0[(1 * 3 + 2) * 9 + 4] = 1.0
        map["kernel_oih_0"] = makeTensor(name: "kernel_oih_0", dims: [channels, 3, 3, 3], values: w0)
        map["const_1"] = makeTensor(name: "const_1", dims: [channels], values: [Float](repeating: 0, count: channels))

        let zeroW = [Float](repeating: 0, count: channels * channels * 3 * 3)
        let zeroB = [Float](repeating: 0, count: channels)
        for i in 1..<(convCount - 1) {
            map["kernel_oih_\(i)"] = makeTensor(name: "kernel_oih_\(i)", dims: [channels, channels, 3, 3], values: zeroW)
            map["const_\(2 * i + 1)"] = makeTensor(name: "const_\(2 * i + 1)", dims: [channels], values: zeroB)
        }

        // Head: [2, F, 3, 3] -> out 0 copies feature 0 (Cb), out 1 copies feature 1 (Cr).
        let headIdx = convCount - 1
        var wHead = [Float](repeating: 0, count: 2 * channels * 3 * 3)
        wHead[(0 * channels + 0) * 9 + 4] = 1.0
        wHead[(1 * channels + 1) * 9 + 4] = 1.0
        map["kernel_oih_\(headIdx)"] = makeTensor(name: "kernel_oih_\(headIdx)", dims: [2, channels, 3, 3], values: wHead)
        map["const_\(2 * headIdx + 1)"] = makeTensor(name: "const_\(2 * headIdx + 1)", dims: [2], values: [0.0, 0.0])

        map["const_\(2 * convCount)"] = makeTensor(name: "const_\(2 * convCount)", dims: [], values: [0.0])
        map["const_\(2 * convCount + 1)"] = makeTensor(name: "const_\(2 * convCount + 1)", dims: [], values: [1.0])
        return map
    }

    /// Builds a 3->2 chroma reconstructor with non-zero spatial 3×3 coupling across ALL layers.
    static func makeCoupledChromaInitializers(blocks: Int = 8, channels: Int = 64) -> [String: ONNXTensor] {
        let convCount = 3 * blocks + 3
        var map: [String: ONNXTensor] = [:]
        map.reserveCapacity(convCount * 2 + 2)

        var w0 = [Float](repeating: 0, count: channels * 3 * 3 * 3)
        for outC in 0..<4 {
            let inC = outC % 3
            let base = (outC * 3 + inC) * 9
            for k in 0..<9 {
                w0[base + k] = (k == 4) ? 0.55 : 0.05
            }
        }
        map["kernel_oih_0"] = makeTensor(name: "kernel_oih_0", dims: [channels, 3, 3, 3], values: w0)
        map["const_1"] = makeTensor(name: "const_1", dims: [channels], values: [Float](repeating: 0.01, count: channels))

        for i in 1..<(convCount - 1) {
            var w = [Float](repeating: 0, count: channels * channels * 3 * 3)
            for c in 0..<4 {
                let inC = (c + i) % 4
                let base = (c * channels + inC) * 9
                for k in 0..<9 {
                    w[base + k] = (k == 4) ? 0.10 : 0.04
                }
            }
            map["kernel_oih_\(i)"] = makeTensor(name: "kernel_oih_\(i)", dims: [channels, channels, 3, 3], values: w)
            map["const_\(2 * i + 1)"] = makeTensor(name: "const_\(2 * i + 1)", dims: [channels], values: [Float](repeating: 0, count: channels))
        }

        let headIdx = convCount - 1
        var wHead = [Float](repeating: 0, count: 2 * channels * 3 * 3)
        for outC in 0..<2 {
            let base = (outC * channels + outC) * 9
            wHead[base + 4] = 0.5
            wHead[base + ((outC * 2 + 1) % 9)] = 0.1
        }
        map["kernel_oih_\(headIdx)"] = makeTensor(name: "kernel_oih_\(headIdx)", dims: [2, channels, 3, 3], values: wHead)
        map["const_\(2 * headIdx + 1)"] = makeTensor(name: "const_\(2 * headIdx + 1)", dims: [2], values: [0.02, 0.02])

        map["const_\(2 * convCount)"] = makeTensor(name: "const_\(2 * convCount)", dims: [], values: [0.0])
        map["const_\(2 * convCount + 1)"] = makeTensor(name: "const_\(2 * convCount + 1)", dims: [], values: [1.0])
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
