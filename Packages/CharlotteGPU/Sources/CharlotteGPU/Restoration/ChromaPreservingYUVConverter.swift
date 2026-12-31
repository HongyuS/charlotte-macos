// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal

/// Configuration for ``ChromaPreservingYUVConverter`` (faithful port of `cards/bake.py:to_video`).
public struct ChromaPreservingConfiguration: Sendable, Equatable {
    /// Number of iterative bicubic upsample-diff-correct rounds (`cards/bake.py`: `8`).
    public var iterations: Int
    /// YUV color matrix (`cards/bake.py`: `.smpte170m`).
    public var matrix: ColorStandard
    /// Output pixel format (`.yuv420p8` or `.yuv420p10`).
    public var targetFormat: YUVPixelFormat
    /// Output quantization range (`cards/bake.py`: `.limited`).
    public var range: ColorRange

    public init(
        iterations: Int = 8,
        matrix: ColorStandard = .smpte170m,
        targetFormat: YUVPixelFormat = .yuv420p10,
        range: ColorRange = .limited
    ) {
        self.iterations = iterations
        self.matrix = matrix
        self.targetFormat = targetFormat
        self.range = range
    }
}

/// Faithful Metal GPU port of `cards/bake.py:109-128` (`to_video`) and `cards/bake.py:137` (`yuvToRGB`).
///
/// Preserves fine saturated lineart across 4:2:0 chroma subsampling by iterating 8 rounds of
/// Catmull-Rom bicubic upsampling, full-resolution residual differencing, downsampling, and merging.
public final class ChromaPreservingYUVConverter: Sendable {
    private let context: GPUContext

    private struct ColorMatrixParamsMetal {
        var count: UInt32
        var kr: Float
        var kb: Float
    }

    private struct BicubicParamsMetal {
        var srcWidth: UInt32
        var srcHeight: UInt32
        var dstWidth: UInt32
        var dstHeight: UInt32
        var srcOffset: Float
        var dstOffset: Float
    }

    private struct QuantizeParamsMetal {
        var count: UInt32
        var scale: Float
        var offset: Float
        var maxValue: Int32
    }

    public init(context: GPUContext) {
        self.context = context
    }

    /// Converts a linear FP32 ``RGBFloatFrame`` (`[0, 1]`) into a chroma-preserving ``YUV420Frame``
    /// (`YUV420P8`, `YUV420P10`, or `YUV420P16`).
    public func convertRGBToYUV420(
        _ rgb: RGBFloatFrame,
        configuration: ChromaPreservingConfiguration = ChromaPreservingConfiguration()
    ) async throws -> YUV420Frame {
        try autoreleasepool {
            try convertRGBToYUV420Sync(rgb, configuration: configuration)
        }
    }

    private func convertRGBToYUV420Sync(
        _ rgb: RGBFloatFrame,
        configuration: ChromaPreservingConfiguration
    ) throws -> YUV420Frame {
        try Task.checkCancellation()
        let w = rgb.width
        let h = rgb.height
        let cw = (w + 1) / 2
        let ch = (h + 1) / 2
        let fullCount = w * h
        let halfCount = cw * ch
        let fullF32Bytes = fullCount * 4
        let halfF32Bytes = halfCount * 4

        let rBuf = try makeFloatBuffer(rgb.red)
        let gBuf = try makeFloatBuffer(rgb.green)
        let bBuf = try makeFloatBuffer(rgb.blue)

        let yFull = try context.makeSharedBuffer(length: fullF32Bytes)
        let uFull = try context.makeSharedBuffer(length: fullF32Bytes)
        let vFull = try context.makeSharedBuffer(length: fullF32Bytes)

        let uHalf = try context.makeSharedBuffer(length: halfF32Bytes)
        let vHalf = try context.makeSharedBuffer(length: halfF32Bytes)

        let tmpDown = try context.makeSharedBuffer(length: cw * h * 4)
        let tmpUp = try context.makeSharedBuffer(length: w * ch * 4)
        let shownFull = try context.makeSharedBuffer(length: fullF32Bytes)
        let lostFull = try context.makeSharedBuffer(length: fullF32Bytes)
        let lostHalf = try context.makeSharedBuffer(length: halfF32Bytes)

        let target = configuration.targetFormat
        let yOutBuf = try context.makeSharedBuffer(length: fullCount * target.bytesPerSample)
        let uOutBuf = try context.makeSharedBuffer(length: halfCount * target.bytesPerSample)
        let vOutBuf = try context.makeSharedBuffer(length: halfCount * target.bytesPerSample)

        let rgbToYuvPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "rgb_to_yuv444_f32")
        let bicubicHPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "bicubic_f32_h")
        let bicubicVPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "bicubic_f32_v")
        let diffPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "diff_f32")
        let addPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "add_inplace_f32")
        let quantPipe = try context.computePipeline(
            library: "ChromaPreservingYUV",
            function: target == .yuv420p8 ? "quantize_f32_to_u8" : "quantize_f32_to_u16"
        )

        let coeffs = configuration.matrix.matrixCoefficients
        var matParams = ColorMatrixParamsMetal(count: UInt32(fullCount), kr: coeffs.kr, kb: coeffs.kb)

        // MPEG-2 left-sited chroma H alignment:
        //   Down 4:4:4 -> 4:2:0: center = (dst + 0.25) * (w / cw) - 0.5
        //   Up   4:2:0 -> 4:4:4: center = (dst + 0.5)  * (cw / w) - 0.25
        // Vertical chroma is center-aligned (0.5 / 0.5).
        var downHParams = BicubicParamsMetal(
            srcWidth: UInt32(w), srcHeight: UInt32(h),
            dstWidth: UInt32(cw), dstHeight: UInt32(h),
            srcOffset: 0.5, dstOffset: 0.25
        )
        var downVParams = BicubicParamsMetal(
            srcWidth: UInt32(cw), srcHeight: UInt32(h),
            dstWidth: UInt32(cw), dstHeight: UInt32(ch),
            srcOffset: 0.5, dstOffset: 0.5
        )
        var upHParams = BicubicParamsMetal(
            srcWidth: UInt32(cw), srcHeight: UInt32(ch),
            dstWidth: UInt32(w), dstHeight: UInt32(ch),
            srcOffset: 0.25, dstOffset: 0.5
        )
        var upVParams = BicubicParamsMetal(
            srcWidth: UInt32(w), srcHeight: UInt32(ch),
            dstWidth: UInt32(w), dstHeight: UInt32(h),
            srcOffset: 0.5, dstOffset: 0.5
        )

        let rounds = max(0, configuration.iterations)

        try context.runCommandBuffer(stage: "ChromaPreservingYUV.rgbToYUV420") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ChromaPreservingYUV", reason: "No compute encoder.")
            }

            func dispatch1D(_ pipe: any MTLComputePipelineState, _ count: Int) {
                let tgW = min(pipe.maxTotalThreadsPerThreadgroup, max(1, count))
                enc.dispatchThreads(
                    MTLSize(width: count, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
                )
                enc.memoryBarrier(scope: .buffers)
            }

            func dispatch2D(_ pipe: any MTLComputePipelineState, _ gw: Int, _ gh: Int) {
                let tg = GPUContext.threadgroupSize2D(for: pipe, width: gw, height: gh)
                enc.dispatchThreads(MTLSize(width: gw, height: gh, depth: 1), threadsPerThreadgroup: tg)
                enc.memoryBarrier(scope: .buffers)
            }

            func encodeDownscale(src: any MTLBuffer, dst: any MTLBuffer) {
                enc.setComputePipelineState(bicubicHPipe)
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(tmpDown, offset: 0, index: 1)
                enc.setBytes(&downHParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicHPipe, cw, h)

                enc.setComputePipelineState(bicubicVPipe)
                enc.setBuffer(tmpDown, offset: 0, index: 0)
                enc.setBuffer(dst, offset: 0, index: 1)
                enc.setBytes(&downVParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicVPipe, cw, ch)
            }

            func encodeUpscale(src: any MTLBuffer, dst: any MTLBuffer) {
                enc.setComputePipelineState(bicubicHPipe)
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(tmpUp, offset: 0, index: 1)
                enc.setBytes(&upHParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicHPipe, w, ch)

                enc.setComputePipelineState(bicubicVPipe)
                enc.setBuffer(tmpUp, offset: 0, index: 0)
                enc.setBuffer(dst, offset: 0, index: 1)
                enc.setBytes(&upVParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicVPipe, w, h)
            }

            // 1. RGB -> YUV444PS
            enc.setComputePipelineState(rgbToYuvPipe)
            enc.setBuffer(rBuf, offset: 0, index: 0)
            enc.setBuffer(gBuf, offset: 0, index: 1)
            enc.setBuffer(bBuf, offset: 0, index: 2)
            enc.setBuffer(yFull, offset: 0, index: 3)
            enc.setBuffer(uFull, offset: 0, index: 4)
            enc.setBuffer(vFull, offset: 0, index: 5)
            enc.setBytes(&matParams, length: MemoryLayout<ColorMatrixParamsMetal>.size, index: 6)
            dispatch1D(rgbToYuvPipe, fullCount)

            // 2. Initial Bicubic downscale + 8-round iterative chroma correction on U and V
            var fullCountU = UInt32(fullCount)
            var halfCountU = UInt32(halfCount)

            for (fullPlane, halfPlane) in [(uFull, uHalf), (vFull, vHalf)] {
                encodeDownscale(src: fullPlane, dst: halfPlane)
                for _ in 0..<rounds {
                    encodeUpscale(src: halfPlane, dst: shownFull)

                    enc.setComputePipelineState(diffPipe)
                    enc.setBuffer(fullPlane, offset: 0, index: 0)
                    enc.setBuffer(shownFull, offset: 0, index: 1)
                    enc.setBuffer(lostFull, offset: 0, index: 2)
                    enc.setBytes(&fullCountU, length: 4, index: 3)
                    dispatch1D(diffPipe, fullCount)

                    encodeDownscale(src: lostFull, dst: lostHalf)

                    enc.setComputePipelineState(addPipe)
                    enc.setBuffer(halfPlane, offset: 0, index: 0)
                    enc.setBuffer(lostHalf, offset: 0, index: 1)
                    enc.setBytes(&halfCountU, length: 4, index: 2)
                    dispatch1D(addPipe, halfCount)
                }
            }

            // 3. Quantize Y, U, V to target integer format
            let (yScale, yOffset, uvScale, uvOffset) = Self.quantizeFactors(
                format: target,
                range: configuration.range
            )
            let maxVal = Int32(target.maxSampleValue)

            enc.setComputePipelineState(quantPipe)

            var yQP = QuantizeParamsMetal(count: UInt32(fullCount), scale: yScale, offset: yOffset, maxValue: maxVal)
            enc.setBuffer(yFull, offset: 0, index: 0)
            enc.setBuffer(yOutBuf, offset: 0, index: 1)
            enc.setBytes(&yQP, length: MemoryLayout<QuantizeParamsMetal>.size, index: 2)
            dispatch1D(quantPipe, fullCount)

            var uQP = QuantizeParamsMetal(count: UInt32(halfCount), scale: uvScale, offset: uvOffset, maxValue: maxVal)
            enc.setBuffer(uHalf, offset: 0, index: 0)
            enc.setBuffer(uOutBuf, offset: 0, index: 1)
            enc.setBytes(&uQP, length: MemoryLayout<QuantizeParamsMetal>.size, index: 2)
            dispatch1D(quantPipe, halfCount)

            var vQP = QuantizeParamsMetal(count: UInt32(halfCount), scale: uvScale, offset: uvOffset, maxValue: maxVal)
            enc.setBuffer(vHalf, offset: 0, index: 0)
            enc.setBuffer(vOutBuf, offset: 0, index: 1)
            enc.setBytes(&vQP, length: MemoryLayout<QuantizeParamsMetal>.size, index: 2)
            dispatch1D(quantPipe, halfCount)

            enc.endEncoding()
        }

        let metadata = ColorMetadata(
            primaries: .bt709,
            transfer: .bt709,
            matrix: configuration.matrix,
            range: configuration.range
        )
        return try YUV420Frame(
            width: w,
            height: h,
            format: target,
            colorMetadata: metadata,
            yPlane: Data(bytes: yOutBuf.contents(), count: fullCount * target.bytesPerSample),
            uPlane: Data(bytes: uOutBuf.contents(), count: halfCount * target.bytesPerSample),
            vPlane: Data(bytes: vOutBuf.contents(), count: halfCount * target.bytesPerSample)
        )
    }

    /// Converts a ``YUV420Frame`` to a linear FP32 ``RGBFloatFrame`` (`[0, 1]`) via Catmull-Rom Bicubic
    /// chroma upsampling (`cards/bake.py:137` equivalent).
    public func convertYUV420ToRGB(_ frame: YUV420Frame) async throws -> RGBFloatFrame {
        try autoreleasepool {
            try convertYUV420ToRGBSync(frame)
        }
    }

    private func convertYUV420ToRGBSync(_ frame: YUV420Frame) throws -> RGBFloatFrame {
        try Task.checkCancellation()
        let w = frame.width
        let h = frame.height
        let cw = frame.chromaWidth
        let ch = frame.chromaHeight
        let fullCount = w * h
        let halfCount = cw * ch

        let ySrc = try context.makeSharedBuffer(from: frame.yPlane)
        let uSrc = try context.makeSharedBuffer(from: frame.uPlane)
        let vSrc = try context.makeSharedBuffer(from: frame.vPlane)

        let yF32 = try context.makeSharedBuffer(length: fullCount * 4)
        let uHalfF32 = try context.makeSharedBuffer(length: halfCount * 4)
        let vHalfF32 = try context.makeSharedBuffer(length: halfCount * 4)
        let tmpUp = try context.makeSharedBuffer(length: w * ch * 4)
        let uFullF32 = try context.makeSharedBuffer(length: fullCount * 4)
        let vFullF32 = try context.makeSharedBuffer(length: fullCount * 4)

        let rOut = try context.makeSharedBuffer(length: fullCount * 4)
        let gOut = try context.makeSharedBuffer(length: fullCount * 4)
        let bOut = try context.makeSharedBuffer(length: fullCount * 4)

        let normPipe = try context.computePipeline(
            library: "Resampling",
            function: frame.format == .yuv420p8 ? "normalize_u8_to_f32" : "normalize_u16_to_f32_scaled"
        )
        let bicubicHPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "bicubic_f32_h")
        let bicubicVPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "bicubic_f32_v")
        let yuvToRgbPipe = try context.computePipeline(library: "ChromaPreservingYUV", function: "yuv444_to_rgb_f32")

        let (yScale, yOffset, uvScale, uvOffset) = Self.quantizeFactors(
            format: frame.format,
            range: frame.colorMetadata.range
        )
        var yNormP = GPUContext.NormalizePlaneParamsMetal(
            count: UInt32(fullCount),
            srcOffset: 0,
            offset: yOffset,
            scale: 1.0 / yScale
        )
        var uvNormP = GPUContext.NormalizePlaneParamsMetal(
            count: UInt32(halfCount),
            srcOffset: 0,
            offset: uvOffset,
            scale: 1.0 / uvScale
        )

        var upHParams = BicubicParamsMetal(
            srcWidth: UInt32(cw), srcHeight: UInt32(ch),
            dstWidth: UInt32(w), dstHeight: UInt32(ch),
            srcOffset: 0.25, dstOffset: 0.5
        )
        var upVParams = BicubicParamsMetal(
            srcWidth: UInt32(w), srcHeight: UInt32(ch),
            dstWidth: UInt32(w), dstHeight: UInt32(h),
            srcOffset: 0.5, dstOffset: 0.5
        )

        let coeffs = frame.colorMetadata.matrix.matrixCoefficients
        var matParams = ColorMatrixParamsMetal(count: UInt32(fullCount), kr: coeffs.kr, kb: coeffs.kb)

        try context.runCommandBuffer(stage: "ChromaPreservingYUV.yuv420ToRGB") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "ChromaPreservingYUV", reason: "No compute encoder.")
            }

            func dispatch1D(_ pipe: any MTLComputePipelineState, _ count: Int) {
                let tgW = min(pipe.maxTotalThreadsPerThreadgroup, max(1, count))
                enc.dispatchThreads(
                    MTLSize(width: count, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
                )
                enc.memoryBarrier(scope: .buffers)
            }

            func dispatch2D(_ pipe: any MTLComputePipelineState, _ gw: Int, _ gh: Int) {
                let tg = GPUContext.threadgroupSize2D(for: pipe, width: gw, height: gh)
                enc.dispatchThreads(MTLSize(width: gw, height: gh, depth: 1), threadsPerThreadgroup: tg)
                enc.memoryBarrier(scope: .buffers)
            }

            enc.setComputePipelineState(normPipe)
            enc.setBuffer(ySrc, offset: 0, index: 0)
            enc.setBuffer(yF32, offset: 0, index: 1)
            enc.setBytes(&yNormP, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
            dispatch1D(normPipe, fullCount)

            enc.setBuffer(uSrc, offset: 0, index: 0)
            enc.setBuffer(uHalfF32, offset: 0, index: 1)
            enc.setBytes(&uvNormP, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
            dispatch1D(normPipe, halfCount)

            enc.setBuffer(vSrc, offset: 0, index: 0)
            enc.setBuffer(vHalfF32, offset: 0, index: 1)
            enc.setBytes(&uvNormP, length: MemoryLayout<GPUContext.NormalizePlaneParamsMetal>.size, index: 2)
            dispatch1D(normPipe, halfCount)

            for (srcHalf, dstFull) in [(uHalfF32, uFullF32), (vHalfF32, vFullF32)] {
                enc.setComputePipelineState(bicubicHPipe)
                enc.setBuffer(srcHalf, offset: 0, index: 0)
                enc.setBuffer(tmpUp, offset: 0, index: 1)
                enc.setBytes(&upHParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicHPipe, w, ch)

                enc.setComputePipelineState(bicubicVPipe)
                enc.setBuffer(tmpUp, offset: 0, index: 0)
                enc.setBuffer(dstFull, offset: 0, index: 1)
                enc.setBytes(&upVParams, length: MemoryLayout<BicubicParamsMetal>.size, index: 2)
                dispatch2D(bicubicVPipe, w, h)
            }

            enc.setComputePipelineState(yuvToRgbPipe)
            enc.setBuffer(yF32, offset: 0, index: 0)
            enc.setBuffer(uFullF32, offset: 0, index: 1)
            enc.setBuffer(vFullF32, offset: 0, index: 2)
            enc.setBuffer(rOut, offset: 0, index: 3)
            enc.setBuffer(gOut, offset: 0, index: 4)
            enc.setBuffer(bOut, offset: 0, index: 5)
            enc.setBytes(&matParams, length: MemoryLayout<ColorMatrixParamsMetal>.size, index: 6)
            dispatch1D(yuvToRgbPipe, fullCount)
            enc.endEncoding()
        }

        return try RGBFloatFrame(
            width: w,
            height: h,
            red: copyFloats(from: rOut, count: fullCount),
            green: copyFloats(from: gOut, count: fullCount),
            blue: copyFloats(from: bOut, count: fullCount)
        )
    }

    private static func quantizeFactors(
        format: YUVPixelFormat,
        range: ColorRange
    ) -> (yScale: Float, yOffset: Float, uvScale: Float, uvOffset: Float) {
        let shift = Float(1 << (format.bitDepth - 8))
        switch range {
        case .limited:
            return (
                yScale: 219.0 * shift,
                yOffset: 16.0 * shift,
                uvScale: 224.0 * shift,
                uvOffset: 128.0 * shift
            )
        case .full:
            let peak = Float(format.maxSampleValue)
            return (
                yScale: peak,
                yOffset: 0.0,
                uvScale: peak,
                uvOffset: 128.0 * shift
            )
        }
    }

    private func makeFloatBuffer(_ array: [Float]) throws -> any MTLBuffer {
        let byteCount = array.count * MemoryLayout<Float>.size
        let buf = try context.makeSharedBuffer(length: byteCount)
        if !array.isEmpty {
            array.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    buf.contents().copyMemory(from: base, byteCount: byteCount)
                }
            }
        }
        return buf
    }

    private func copyFloats(from buffer: any MTLBuffer, count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        let src = buffer.contents().assumingMemoryBound(to: Float.self)
        out.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress?.update(from: src, count: count)
        }
        return out
    }
}
