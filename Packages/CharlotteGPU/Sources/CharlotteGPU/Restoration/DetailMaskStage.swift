// SPDX-License-Identifier: GPL-3.0-only

import Accelerate
import Foundation
import Metal

/// Configuration for ``DetailMaskStage``, matching `vs/default.py:21-25` and `vsdeband.deband_detail_mask`.
public struct DetailMaskConfiguration: Sendable, Equatable {
    /// Post-Retinex Gaussian blur sigma (`vs/default.py`: `1.0`).
    public var sigma: Float
    /// Multi-scale Retinex sigma scales (`fast=True` drops the largest scale and substitutes frame average).
    public var rxSigma0: Float
    public var rxSigma1: Float
    public var rxSigma2: Float
    /// Optional pre-filter Gaussian blur sigma applied to luma before Retinex (`vsdeband` default: `1.0`).
    public var prefilterSigma: Float?
    /// Retinex branch binarization threshold in `[0, 1]` (`vs/default.py`: `0.01`).
    public var brz0: Float
    /// Prewitt edge-mask binarization threshold in `[0, 1]` (`vs/default.py`: `0.015`).
    public var brz1: Float
    /// Lower quantile clip for `vszip.PlaneMinMax` (`vsdeband` default: `0.001`).
    public var lowerQuantile: Float
    /// Upper quantile clip for `vszip.PlaneMinMax` (`vsdeband` default: `0.005`).
    public var upperQuantile: Float
    /// Whether to apply `vs/default.py`'s trailing `.std.Maximum().std.BoxBlur(hradius=1, vradius=1)`.
    public var applyTrailingDilateAndBoxBlur: Bool

    public init(
        sigma: Float = 1.0,
        rxSigma0: Float = 50.0,
        rxSigma1: Float = 200.0,
        rxSigma2: Float = 350.0,
        prefilterSigma: Float? = 1.0,
        brz0: Float = 0.01,
        brz1: Float = 0.015,
        lowerQuantile: Float = 0.001,
        upperQuantile: Float = 0.005,
        applyTrailingDilateAndBoxBlur: Bool = true
    ) {
        self.sigma = sigma
        self.rxSigma0 = rxSigma0
        self.rxSigma1 = rxSigma1
        self.rxSigma2 = rxSigma2
        self.prefilterSigma = prefilterSigma
        self.brz0 = brz0
        self.brz1 = brz1
        self.lowerQuantile = lowerQuantile
        self.upperQuantile = upperQuantile
        self.applyTrailingDilateAndBoxBlur = applyTrailingDilateAndBoxBlur
    }

    /// Upstream Charlotte `vs/default.py` preset.
    public static let charlotteDefault = DetailMaskConfiguration()
}

/// Faithful Metal port of `vsdeband.deband_detail_mask` + `.std.Maximum().std.BoxBlur(1, 1)`.
///
/// Mirrors `vsrgtools` `_fast=True` Bilinear downscale + `Gaussian(sigma=0.9, taps=3)` upscale Retinex,
/// `vszip.PlaneMinMax(0.001, 0.005)` 65536-bin quantile stretch, pre-binarized `edgemasks.Prewitt`,
/// morphological closing, and `RemoveGrain(mode=17)` (`MINMAX_MEDIAN_OPP`).
public final class DetailMaskStage: Sendable {
    private let context: GPUContext
    public let configuration: DetailMaskConfiguration

    private struct PlaneSizeMetal {
        var width: UInt32
        var height: UInt32
    }

    private struct GaussParamsMetal {
        var width: UInt32
        var height: UInt32
        var sigma: Float
        var radius: Int32
    }

    private struct ResampleParamsMetal {
        var srcWidth: UInt32
        var srcHeight: UInt32
        var dstWidth: UInt32
        var dstHeight: UInt32
        var sigma: Float
        var taps: Int32
    }

    private struct BoxBlurParamsMetal {
        var width: UInt32
        var height: UInt32
        var radius: Int32
    }

    private struct ReduceCountParamsMetal {
        var count: UInt32
        var numGroups: UInt32
    }

    private struct QuantileParamsMetal {
        var lowLimit: UInt64
        var highLimit: UInt64
    }

    public init(context: GPUContext, configuration: DetailMaskConfiguration = .charlotteDefault) {
        self.context = context
        self.configuration = configuration
    }

    /// Computes the 16-bit single-plane detail mask (`0...65535`) for a 16-bit luma plane.
    public func computeMask(luma16: Data, width: Int, height: Int) throws -> Data {
        try autoreleasepool {
            try Task.checkCancellation()
            guard width > 0, height > 0 else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: width,
                    height: height,
                    reason: "Detail mask requires positive dimensions."
                )
            }
            let (pixels, pixOverflow) = width.multipliedReportingOverflow(by: height)
            let (expectedBytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 2)
            guard !pixOverflow, !byteOverflow else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: width,
                    height: height,
                    reason: "Detail mask dimensions overflow byte count calculation."
                )
            }
            guard luma16.count == expectedBytes else {
                throw CharlotteGPUError.invalidPlaneSize(plane: "Y16", expected: expectedBytes, actual: luma16.count)
            }

            let srcBuf = try context.makeSharedBuffer(from: luma16)
            let maskBuf = try computeMaskBuffer(luma16Buf: srcBuf, width: width, height: height)
            return Data(bytes: maskBuf.contents(), count: expectedBytes)
        }
    }

    /// Computes the detail mask using a single command buffer and 100% GPU reductions (zero CPU stalls).
    internal func computeMaskBuffer(
        luma16Buf: any MTLBuffer,
        width: Int,
        height: Int
    ) throws -> any MTLBuffer {
        try Task.checkCancellation()
        let outBuf = try context.makeSharedBuffer(length: width * height * 2)
        try context.runCommandBuffer(stage: "DetailMask.singleCB") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            _ = try encodeComputeMask(
                into: enc,
                luma16Buf: luma16Buf,
                width: width,
                height: height,
                outputBuf: outBuf
            )
            enc.endEncoding()
        }
        return outBuf
    }

    /// Encodes the ENTIRE `DetailMaskStage` (Gaussian prefilter, GPU stats reduction, fast 3-scale Retinex,
    /// GPU min/max + 65536-bin histogram quantile stretch, Prewitt, morphology, RemoveGrain mode 17,
    /// and trailing Max+BoxBlur) into an existing `MTLComputeCommandEncoder` with zero CPU readbacks.
    internal func encodeComputeMask(
        into enc: any MTLComputeCommandEncoder,
        luma16Buf: any MTLBuffer,
        width: Int,
        height: Int,
        outputBuf: (any MTLBuffer)? = nil
    ) throws -> any MTLBuffer {
        let pixelCount = width * height
        let u16Bytes = pixelCount * 2
        let f32Bytes = pixelCount * 4
        var size = PlaneSizeMetal(width: UInt32(width), height: UInt32(height))
        var countU = UInt32(pixelCount)

        func dispatch2D(_ pipe: any MTLComputePipelineState, w: Int = width, h: Int = height) {
            let tg = GPUContext.threadgroupSize2D(for: pipe, width: w, height: h)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)
            enc.memoryBarrier(scope: .buffers)
        }

        // Step 1: Optional Gaussian prefilter on luma before Retinex.
        let pfBuf: any MTLBuffer
        if let pfSigma = configuration.prefilterSigma, pfSigma > 0 {
            pfBuf = try encodeGaussBlurU16(into: enc, src: luma16Buf, width: width, height: height, sigma: pfSigma)
        } else {
            pfBuf = luma16Buf
        }

        // Step 2a: Exact GPU parallel reduction for min, max, and avg on pfBuf.
        let reduceTG = 256
        let numGroups = max(1, min(256, (pixelCount + reduceTG - 1) / reduceTG))
        var reduceParams = ReduceCountParamsMetal(count: UInt32(pixelCount), numGroups: UInt32(numGroups))

        let partialU16StatsBuf = try context.makePrivateBuffer(length: numGroups * 16) // U16StatsPartial = 16 bytes
        let statsBuf = try context.makePrivateBuffer(length: 16) // DetailMaskStats = 16 bytes

        let reduceU16Part1 = try context.computePipeline(library: "DetailMask", function: "reduce_stats_u16_part1")
        let reduceU16Part2 = try context.computePipeline(library: "DetailMask", function: "reduce_stats_u16_part2")
        let normPipe = try context.computePipeline(library: "DetailMask", function: "normalize_u16_to_f32_from_stats")

        enc.setComputePipelineState(reduceU16Part1)
        enc.setBuffer(pfBuf, offset: 0, index: 0)
        enc.setBuffer(partialU16StatsBuf, offset: 0, index: 1)
        enc.setBytes(&reduceParams, length: MemoryLayout<ReduceCountParamsMetal>.size, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: numGroups, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: reduceTG, height: 1, depth: 1)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(reduceU16Part2)
        enc.setBuffer(partialU16StatsBuf, offset: 0, index: 0)
        enc.setBuffer(statsBuf, offset: 0, index: 1)
        enc.setBytes(&reduceParams, length: MemoryLayout<ReduceCountParamsMetal>.size, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: reduceTG, height: 1, depth: 1)
        )
        enc.memoryBarrier(scope: .buffers)

        // Normalize luma to [0, 1] FP32 using GPU-computed stats.
        let lumaNormBuf = try context.makePrivateBuffer(length: f32Bytes)
        enc.setComputePipelineState(normPipe)
        enc.setBuffer(pfBuf, offset: 0, index: 0)
        enc.setBuffer(lumaNormBuf, offset: 0, index: 1)
        enc.setBytes(&countU, length: 4, index: 2)
        enc.setBuffer(statsBuf, offset: 0, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: normPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        // Step 2b: Fast Retinex Gaussian blurs for the two smaller sigmas (largest replaced by avgNorm).
        let sortedSigmas = [configuration.rxSigma0, configuration.rxSigma1, configuration.rxSigma2].sorted()
        let g1Buf: any MTLBuffer = sortedSigmas[0] > 0
            ? try encodeFastGaussBlurF32(into: enc, src: lumaNormBuf, width: width, height: height, sigma: sortedSigmas[0])
            : lumaNormBuf
        let g2Buf: any MTLBuffer = sortedSigmas[1] > 0
            ? try encodeFastGaussBlurF32(into: enc, src: lumaNormBuf, width: width, height: height, sigma: sortedSigmas[1])
            : lumaNormBuf

        // Step 2c: MSR log combination reading avgNorm directly from statsBuf.
        let msrBuf = try context.makePrivateBuffer(length: f32Bytes)
        let msrPipe = try context.computePipeline(library: "DetailMask", function: "msr_combine_3scale_f32_from_stats")
        enc.setComputePipelineState(msrPipe)
        enc.setBuffer(lumaNormBuf, offset: 0, index: 0)
        enc.setBuffer(g1Buf, offset: 0, index: 1)
        enc.setBuffer(g2Buf, offset: 0, index: 2)
        enc.setBuffer(msrBuf, offset: 0, index: 3)
        enc.setBytes(&countU, length: 4, index: 4)
        enc.setBuffer(statsBuf, offset: 0, index: 5)
        Self.dispatch1D(encoder: enc, pipeline: msrPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        // Step 2d: GPU min-max reduction on msrBuf + zero 65536-bin histogram + normalize & histogram.
        let partialMinMaxBuf = try context.makePrivateBuffer(length: numGroups * MemoryLayout<SIMD2<Float>>.size)
        let msrStatsBuf = try context.makePrivateBuffer(length: MemoryLayout<SIMD2<Float>>.size)
        let histBins = 65536
        let histBuf = try context.makePrivateBuffer(length: histBins * MemoryLayout<UInt32>.size)

        let reduceF32Part1 = try context.computePipeline(library: "DetailMask", function: "reduce_minmax_f32_part1")
        let reduceF32Part2 = try context.computePipeline(library: "DetailMask", function: "reduce_minmax_f32_part2")
        let zeroPipe = try context.computePipeline(library: "DetailMask", function: "zero_u32")
        let histPipe = try context.computePipeline(library: "DetailMask", function: "normalize_and_histogram_f32_from_stats")

        enc.setComputePipelineState(reduceF32Part1)
        enc.setBuffer(msrBuf, offset: 0, index: 0)
        enc.setBuffer(partialMinMaxBuf, offset: 0, index: 1)
        enc.setBytes(&reduceParams, length: MemoryLayout<ReduceCountParamsMetal>.size, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: numGroups, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: reduceTG, height: 1, depth: 1)
        )
        // Zero histogram concurrently with part1 before the barrier.
        var histBinsU = UInt32(histBins)
        enc.setComputePipelineState(zeroPipe)
        enc.setBuffer(histBuf, offset: 0, index: 0)
        enc.setBytes(&histBinsU, length: 4, index: 1)
        Self.dispatch1D(encoder: enc, pipeline: zeroPipe, count: histBins)
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(reduceF32Part2)
        enc.setBuffer(partialMinMaxBuf, offset: 0, index: 0)
        enc.setBuffer(msrStatsBuf, offset: 0, index: 1)
        enc.setBytes(&reduceParams, length: MemoryLayout<ReduceCountParamsMetal>.size, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: reduceTG, height: 1, depth: 1)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(histPipe)
        enc.setBuffer(msrBuf, offset: 0, index: 0)
        enc.setBuffer(histBuf, offset: 0, index: 1)
        enc.setBytes(&countU, length: 4, index: 2)
        enc.setBuffer(msrStatsBuf, offset: 0, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: histPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        // Step 2e: Compute exact histogram quantiles on GPU & stretch MSR to UInt16 Retinex plane.
        let quantileBuf = try context.makePrivateBuffer(length: MemoryLayout<SIMD2<Float>>.size)
        let lowLimit = UInt64(Double(pixelCount) * Double(configuration.lowerQuantile))
        let highLimit = UInt64(Double(pixelCount) * Double(configuration.upperQuantile))
        var qParams = QuantileParamsMetal(lowLimit: lowLimit, highLimit: highLimit)

        let quantPipe = try context.computePipeline(library: "DetailMask", function: "compute_histogram_quantiles_65536")
        enc.setComputePipelineState(quantPipe)
        enc.setBuffer(histBuf, offset: 0, index: 0)
        enc.setBuffer(quantileBuf, offset: 0, index: 1)
        enc.setBytes(&qParams, length: MemoryLayout<QuantileParamsMetal>.size, index: 2)
        enc.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        enc.memoryBarrier(scope: .buffers)

        let retBuf = try context.makePrivateBuffer(length: u16Bytes)
        let stretchPipe = try context.computePipeline(library: "DetailMask", function: "quantile_stretch_f32_to_u16_from_buf")
        enc.setComputePipelineState(stretchPipe)
        enc.setBuffer(msrBuf, offset: 0, index: 0)
        enc.setBuffer(retBuf, offset: 0, index: 1)
        enc.setBytes(&countU, length: 4, index: 2)
        enc.setBuffer(quantileBuf, offset: 0, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: stretchPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        // Step 3: blur_ret = gauss_blur(ret, sigma)
        let blurRetBuf: any MTLBuffer
        if configuration.sigma > 0 {
            blurRetBuf = try encodeGaussBlurU16(into: enc, src: retBuf, width: width, height: height, sigma: configuration.sigma)
        } else {
            blurRetBuf = retBuf
        }

        // Steps 4–11: Morphology, Prewitt, merge, RemoveGrain(17), and trailing Max+BoxBlur.
        let brz0Threshold = UInt32(min(max(Int((Double(configuration.brz0) * 65535.0).rounded()), 0), 65535))
        let brz1Threshold = UInt32(min(max(Int((Double(configuration.brz1) * 65535.0).rounded()), 0), 65535))

        let scratchA = try context.makePrivateBuffer(length: u16Bytes)
        let scratchB = try outputBuf ?? context.makePrivateBuffer(length: u16Bytes)
        let scratchC = try context.makePrivateBuffer(length: u16Bytes)
        let retBranchOut = try context.makePrivateBuffer(length: u16Bytes)
        let prewittBranchOut = try context.makePrivateBuffer(length: u16Bytes)

        let subPipe = try context.computePipeline(library: "DetailMask", function: "sub_saturate_u16")
        let deflatePipe = try context.computePipeline(library: "DetailMask", function: "deflate_3x3_u16")
        let inflatePipe = try context.computePipeline(library: "DetailMask", function: "inflate_3x3_u16")
        let boxHPipe = try context.computePipeline(library: "DetailMask", function: "box_blur_u16_h")
        let boxVPipe = try context.computePipeline(library: "DetailMask", function: "box_blur_u16_v")
        let maxBrzPipe = try context.computePipeline(library: "DetailMask", function: "max_and_binarize_u16")
        let brzPipe = try context.computePipeline(library: "DetailMask", function: "binarize_u16")
        let maxPipe = try context.computePipeline(library: "DetailMask", function: "maximum_3x3_u16")
        let minPipe = try context.computePipeline(library: "DetailMask", function: "minimum_3x3_u16")
        let prewittPipe = try context.computePipeline(library: "DetailMask", function: "prewitt_edgemask_binarize_u16")
        let addPipe = try context.computePipeline(library: "DetailMask", function: "add_saturate_u16")
        let rg17Pipe = try context.computePipeline(library: "DetailMask", function: "remove_grain_mode17_u16")

        // --- Retinex branch ---
        enc.setComputePipelineState(subPipe)
        enc.setBuffer(blurRetBuf, offset: 0, index: 0)
        enc.setBuffer(retBuf, offset: 0, index: 1)
        enc.setBuffer(scratchA, offset: 0, index: 2)
        enc.setBytes(&countU, length: 4, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: subPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(deflatePipe)
        enc.setBuffer(scratchA, offset: 0, index: 0)
        enc.setBuffer(scratchB, offset: 0, index: 1)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        dispatch2D(deflatePipe)

        var box4 = BoxBlurParamsMetal(width: UInt32(width), height: UInt32(height), radius: 4)
        enc.setComputePipelineState(boxHPipe)
        enc.setBuffer(scratchB, offset: 0, index: 0)
        enc.setBuffer(scratchA, offset: 0, index: 1)
        enc.setBytes(&box4, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
        dispatch2D(boxHPipe)

        enc.setComputePipelineState(boxVPipe)
        enc.setBuffer(scratchA, offset: 0, index: 0)
        enc.setBuffer(scratchC, offset: 0, index: 1)
        enc.setBytes(&box4, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
        dispatch2D(boxVPipe)

        var thr0 = brz0Threshold
        enc.setComputePipelineState(maxBrzPipe)
        enc.setBuffer(scratchB, offset: 0, index: 0)
        enc.setBuffer(scratchC, offset: 0, index: 1)
        enc.setBuffer(scratchA, offset: 0, index: 2)
        enc.setBytes(&countU, length: 4, index: 3)
        enc.setBytes(&thr0, length: 4, index: 4)
        Self.dispatch1D(encoder: enc, pipeline: maxBrzPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        var cur = scratchA
        var nxt = scratchB
        enc.setComputePipelineState(maxPipe)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        for _ in 0..<3 {
            enc.setBuffer(cur, offset: 0, index: 0)
            enc.setBuffer(nxt, offset: 0, index: 1)
            dispatch2D(maxPipe)
            swap(&cur, &nxt)
        }
        enc.setComputePipelineState(minPipe)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        for i in 0..<3 {
            let target = (i == 2) ? retBranchOut : nxt
            enc.setBuffer(cur, offset: 0, index: 0)
            enc.setBuffer(target, offset: 0, index: 1)
            dispatch2D(minPipe)
            if i < 2 {
                swap(&cur, &nxt)
            }
        }

        // --- Prewitt branch ---
        var thr1 = brz1Threshold
        enc.setComputePipelineState(prewittPipe)
        enc.setBuffer(luma16Buf, offset: 0, index: 0)
        enc.setBuffer(scratchA, offset: 0, index: 1)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        enc.setBytes(&thr1, length: 4, index: 3)
        dispatch2D(prewittPipe)

        enc.setComputePipelineState(deflatePipe)
        enc.setBuffer(scratchA, offset: 0, index: 0)
        enc.setBuffer(scratchB, offset: 0, index: 1)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        dispatch2D(deflatePipe)

        enc.setComputePipelineState(inflatePipe)
        enc.setBuffer(scratchB, offset: 0, index: 0)
        enc.setBuffer(scratchA, offset: 0, index: 1)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        dispatch2D(inflatePipe)

        enc.setComputePipelineState(brzPipe)
        enc.setBuffer(scratchA, offset: 0, index: 0)
        enc.setBuffer(scratchB, offset: 0, index: 1)
        enc.setBytes(&countU, length: 4, index: 2)
        enc.setBytes(&thr1, length: 4, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: brzPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        cur = scratchB
        nxt = scratchA
        enc.setComputePipelineState(maxPipe)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        for _ in 0..<2 {
            enc.setBuffer(cur, offset: 0, index: 0)
            enc.setBuffer(nxt, offset: 0, index: 1)
            dispatch2D(maxPipe)
            swap(&cur, &nxt)
        }
        enc.setComputePipelineState(minPipe)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        for i in 0..<2 {
            let target = (i == 1) ? prewittBranchOut : nxt
            enc.setBuffer(cur, offset: 0, index: 0)
            enc.setBuffer(target, offset: 0, index: 1)
            dispatch2D(minPipe)
            if i < 1 {
                swap(&cur, &nxt)
            }
        }

        // --- Merge & RemoveGrain(mode=17) ---
        enc.setComputePipelineState(addPipe)
        enc.setBuffer(retBranchOut, offset: 0, index: 0)
        enc.setBuffer(prewittBranchOut, offset: 0, index: 1)
        enc.setBuffer(scratchA, offset: 0, index: 2)
        enc.setBytes(&countU, length: 4, index: 3)
        Self.dispatch1D(encoder: enc, pipeline: addPipe, count: pixelCount)
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(rg17Pipe)
        enc.setBuffer(scratchA, offset: 0, index: 0)
        enc.setBuffer(scratchB, offset: 0, index: 1)
        enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
        dispatch2D(rg17Pipe)

        if configuration.applyTrailingDilateAndBoxBlur {
            enc.setComputePipelineState(maxPipe)
            enc.setBuffer(scratchB, offset: 0, index: 0)
            enc.setBuffer(scratchA, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            dispatch2D(maxPipe)

            var box1 = BoxBlurParamsMetal(width: UInt32(width), height: UInt32(height), radius: 1)
            enc.setComputePipelineState(boxHPipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchC, offset: 0, index: 1)
            enc.setBytes(&box1, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
            dispatch2D(boxHPipe)

            enc.setComputePipelineState(boxVPipe)
            enc.setBuffer(scratchC, offset: 0, index: 0)
            enc.setBuffer(scratchB, offset: 0, index: 1)
            enc.setBytes(&box1, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
            dispatch2D(boxVPipe)
        }

        return scratchB
    }

    private func encodeGaussBlurU16(
        into enc: any MTLComputeCommandEncoder,
        src: any MTLBuffer,
        width: Int,
        height: Int,
        sigma: Float
    ) throws -> any MTLBuffer {
        let radius = max(1, Int(ceil(Double(sigma) * 6.0 + 1.0)) / 2)
        let tmpBuf = try context.makePrivateBuffer(length: width * height * 4)
        let dstBuf = try context.makePrivateBuffer(length: width * height * 2)

        let hPipe = try context.computePipeline(library: "DetailMask", function: "gauss_blur_u16_to_f32_h")
        let vPipe = try context.computePipeline(library: "DetailMask", function: "gauss_blur_f32_to_u16_v")
        var params = GaussParamsMetal(width: UInt32(width), height: UInt32(height), sigma: sigma, radius: Int32(radius))

        enc.setComputePipelineState(hPipe)
        enc.setBuffer(src, offset: 0, index: 0)
        enc.setBuffer(tmpBuf, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<GaussParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: hPipe, width: width, height: height)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(vPipe)
        enc.setBuffer(tmpBuf, offset: 0, index: 0)
        enc.setBuffer(dstBuf, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<GaussParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: vPipe, width: width, height: height)
        )
        enc.memoryBarrier(scope: .buffers)
        return dstBuf
    }

    private func encodeFastGaussBlurF32(
        into enc: any MTLComputeCommandEncoder,
        src: any MTLBuffer,
        width: Int,
        height: Int,
        sigma: Float
    ) throws -> any MTLBuffer {
        let wDown = Self.fastDownscaleDim(width, sigma: Double(sigma))
        let hDown = Self.fastDownscaleDim(height, sigma: Double(sigma))

        let downTemp = try context.makePrivateBuffer(length: wDown * height * 4)
        let downFull = try context.makePrivateBuffer(length: wDown * hDown * 4)
        let upTemp = try context.makePrivateBuffer(length: width * hDown * 4)
        let upFull = try context.makePrivateBuffer(length: width * height * 4)

        let downH = try context.computePipeline(library: "DetailMask", function: "bilinear_downscale_f32_h")
        let downV = try context.computePipeline(library: "DetailMask", function: "bilinear_downscale_f32_v")
        let upH = try context.computePipeline(library: "DetailMask", function: "gaussian_upscale_f32_h")
        let upV = try context.computePipeline(library: "DetailMask", function: "gaussian_upscale_f32_v")

        let sigmaConst: Float = 0.9
        let taps: Int32 = Int32(Int(ceil(Double(sigmaConst) * 6.0 + 1.0)) / 2)

        var downParams = ResampleParamsMetal(
            srcWidth: UInt32(width), srcHeight: UInt32(height),
            dstWidth: UInt32(wDown), dstHeight: UInt32(hDown),
            sigma: sigmaConst, taps: taps
        )
        var upParams = ResampleParamsMetal(
            srcWidth: UInt32(wDown), srcHeight: UInt32(hDown),
            dstWidth: UInt32(width), dstHeight: UInt32(height),
            sigma: sigmaConst, taps: taps
        )

        enc.setComputePipelineState(downH)
        enc.setBuffer(src, offset: 0, index: 0)
        enc.setBuffer(downTemp, offset: 0, index: 1)
        enc.setBytes(&downParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: wDown, height: height, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: downH, width: wDown, height: height)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(downV)
        enc.setBuffer(downTemp, offset: 0, index: 0)
        enc.setBuffer(downFull, offset: 0, index: 1)
        enc.setBytes(&downParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: wDown, height: hDown, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: downV, width: wDown, height: hDown)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(upH)
        enc.setBuffer(downFull, offset: 0, index: 0)
        enc.setBuffer(upTemp, offset: 0, index: 1)
        enc.setBytes(&upParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: width, height: hDown, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: upH, width: width, height: hDown)
        )
        enc.memoryBarrier(scope: .buffers)

        enc.setComputePipelineState(upV)
        enc.setBuffer(upTemp, offset: 0, index: 0)
        enc.setBuffer(upFull, offset: 0, index: 1)
        enc.setBytes(&upParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
        enc.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: upV, width: width, height: height)
        )
        enc.memoryBarrier(scope: .buffers)

        return upFull
    }

    /// Multi-command-buffer CPU-reduction reference implementation retained strictly for bit-exact parity testing.
    internal func computeMaskReferenceCPUStats(luma16: Data, width: Int, height: Int) throws -> Data {
        try autoreleasepool {
            let srcBuf = try context.makeSharedBuffer(from: luma16)
            let maskBuf = try computeMaskBufferReferenceCPUStats(luma16Buf: srcBuf, width: width, height: height)
            return Data(bytes: maskBuf.contents(), count: width * height * 2)
        }
    }

    private func computeMaskBufferReferenceCPUStats(
        luma16Buf: any MTLBuffer,
        width: Int,
        height: Int
    ) throws -> any MTLBuffer {
        try Task.checkCancellation()
        let pixelCount = width * height
        let u16Bytes = pixelCount * 2
        let f32Bytes = pixelCount * 4

        // Step 1: Optional Gaussian prefilter on luma before Retinex.
        let pfBuf: any MTLBuffer
        if let pfSigma = configuration.prefilterSigma, pfSigma > 0 {
            pfBuf = try runGaussBlurU16(src: luma16Buf, width: width, height: height, sigma: pfSigma)
        } else {
            pfBuf = luma16Buf
        }

        // Step 2a: Compute exact plane min, max, and average on pfBuf (unified shared memory).
        let (minU16, maxU16, avgU16) = Self.statsU16(buffer: pfBuf, count: pixelCount)
        let rangeU16 = maxU16 - minU16
        let invRange: Float = rangeU16 > 0 ? (1.0 / rangeU16) : 0.0
        let avgNorm: Float = rangeU16 > 0 ? ((avgU16 - minU16) * invRange) : 0.0

        // Normalize luma to [0, 1] FP32.
        let lumaNormBuf = try context.makeSharedBuffer(length: f32Bytes)
        let normPipe = try context.computePipeline(library: "DetailMask", function: "normalize_u16_to_f32")
        try context.runCommandBuffer(stage: "DetailMask.normalizeU16") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            var countU = UInt32(pixelCount)
            var minInv = SIMD2<Float>(minU16, invRange)
            enc.setComputePipelineState(normPipe)
            enc.setBuffer(pfBuf, offset: 0, index: 0)
            enc.setBuffer(lumaNormBuf, offset: 0, index: 1)
            enc.setBytes(&countU, length: 4, index: 2)
            enc.setBytes(&minInv, length: MemoryLayout<SIMD2<Float>>.size, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: normPipe, count: pixelCount)
            enc.endEncoding()
        }

        // Step 2b: Fast Retinex Gaussian blurs for the two smaller sigmas (largest replaced by avgNorm).
        let sortedSigmas = [configuration.rxSigma0, configuration.rxSigma1, configuration.rxSigma2].sorted()
        let g1Buf: any MTLBuffer = sortedSigmas[0] > 0
            ? try runFastGaussBlurF32(src: lumaNormBuf, width: width, height: height, sigma: sortedSigmas[0])
            : lumaNormBuf
        let g2Buf: any MTLBuffer = sortedSigmas[1] > 0
            ? try runFastGaussBlurF32(src: lumaNormBuf, width: width, height: height, sigma: sortedSigmas[1])
            : lumaNormBuf

        // Step 2c: MSR log combination.
        let msrBuf = try context.makeSharedBuffer(length: f32Bytes)
        let msrPipe = try context.computePipeline(library: "DetailMask", function: "msr_combine_3scale_f32")
        try context.runCommandBuffer(stage: "DetailMask.msrCombine") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            var countU = UInt32(pixelCount)
            var avgF = avgNorm
            enc.setComputePipelineState(msrPipe)
            enc.setBuffer(lumaNormBuf, offset: 0, index: 0)
            enc.setBuffer(g1Buf, offset: 0, index: 1)
            enc.setBuffer(g2Buf, offset: 0, index: 2)
            enc.setBuffer(msrBuf, offset: 0, index: 3)
            enc.setBytes(&countU, length: 4, index: 4)
            enc.setBytes(&avgF, length: 4, index: 5)
            Self.dispatch1D(encoder: enc, pipeline: msrPipe, count: pixelCount)
            enc.endEncoding()
        }

        // Step 2d: Min-max normalize MSR and build 65536-bin histogram for PlaneMinMax quantile stretch.
        let (msrMin, msrMax) = Self.minMaxF32(buffer: msrBuf, count: pixelCount)
        let msrInvRange: Float = (msrMax > msrMin) ? (1.0 / (msrMax - msrMin)) : 0.0
        let histBins = 65536
        let histBuf = try context.makeSharedBuffer(length: histBins * MemoryLayout<UInt32>.size)
        memset(histBuf.contents(), 0, histBins * MemoryLayout<UInt32>.size)

        let histPipe = try context.computePipeline(library: "DetailMask", function: "normalize_and_histogram_f32")
        try context.runCommandBuffer(stage: "DetailMask.msrHistogram") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            var countU = UInt32(pixelCount)
            var minInv = SIMD2<Float>(msrMin, msrInvRange)
            enc.setComputePipelineState(histPipe)
            enc.setBuffer(msrBuf, offset: 0, index: 0)
            enc.setBuffer(histBuf, offset: 0, index: 1)
            enc.setBytes(&countU, length: 4, index: 2)
            enc.setBytes(&minInv, length: MemoryLayout<SIMD2<Float>>.size, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: histPipe, count: pixelCount)
            enc.endEncoding()
        }

        // Step 2e: Compute quantiles from 65536-bin histogram and stretch to UInt16 Retinex plane.
        let (psmMin, psmMax) = Self.histogramQuantiles(
            histBuf: histBuf,
            bins: histBins,
            totalPixels: pixelCount,
            lowerThr: configuration.lowerQuantile,
            upperThr: configuration.upperQuantile
        )

        let retBuf = try context.makeSharedBuffer(length: u16Bytes)
        let stretchPipe = try context.computePipeline(library: "DetailMask", function: "quantile_stretch_f32_to_u16")
        try context.runCommandBuffer(stage: "DetailMask.quantileStretch") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            var countU = UInt32(pixelCount)
            var minMax = SIMD2<Float>(psmMin, psmMax)
            enc.setComputePipelineState(stretchPipe)
            enc.setBuffer(msrBuf, offset: 0, index: 0)
            enc.setBuffer(retBuf, offset: 0, index: 1)
            enc.setBytes(&countU, length: 4, index: 2)
            enc.setBytes(&minMax, length: MemoryLayout<SIMD2<Float>>.size, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: stretchPipe, count: pixelCount)
            enc.endEncoding()
        }

        // Step 3: blur_ret = gauss_blur(ret, sigma) (skip when sigma <= 0 to prevent division by zero in Gaussian kernel)
        let blurRetBuf: any MTLBuffer
        if configuration.sigma > 0 {
            blurRetBuf = try runGaussBlurU16(src: retBuf, width: width, height: height, sigma: configuration.sigma)
        } else {
            blurRetBuf = retBuf
        }

        // Steps 4–11: Run remaining morphology, Prewitt, merge, RemoveGrain(17), and trailing Max+BoxBlur
        // inside a single Metal command buffer for maximum throughput.
        let brz0Threshold = UInt32(min(max(Int((Double(configuration.brz0) * 65535.0).rounded()), 0), 65535))
        let brz1Threshold = UInt32(min(max(Int((Double(configuration.brz1) * 65535.0).rounded()), 0), 65535))

        let scratchA = try context.makeSharedBuffer(length: u16Bytes)
        let scratchB = try context.makeSharedBuffer(length: u16Bytes)
        let scratchC = try context.makeSharedBuffer(length: u16Bytes)
        let retBranchOut = try context.makeSharedBuffer(length: u16Bytes)
        let prewittBranchOut = try context.makeSharedBuffer(length: u16Bytes)

        let subPipe = try context.computePipeline(library: "DetailMask", function: "sub_saturate_u16")
        let deflatePipe = try context.computePipeline(library: "DetailMask", function: "deflate_3x3_u16")
        let inflatePipe = try context.computePipeline(library: "DetailMask", function: "inflate_3x3_u16")
        let boxHPipe = try context.computePipeline(library: "DetailMask", function: "box_blur_u16_h")
        let boxVPipe = try context.computePipeline(library: "DetailMask", function: "box_blur_u16_v")
        let maxBrzPipe = try context.computePipeline(library: "DetailMask", function: "max_and_binarize_u16")
        let brzPipe = try context.computePipeline(library: "DetailMask", function: "binarize_u16")
        let maxPipe = try context.computePipeline(library: "DetailMask", function: "maximum_3x3_u16")
        let minPipe = try context.computePipeline(library: "DetailMask", function: "minimum_3x3_u16")
        let prewittPipe = try context.computePipeline(library: "DetailMask", function: "prewitt_edgemask_binarize_u16")
        let addPipe = try context.computePipeline(library: "DetailMask", function: "add_saturate_u16")
        let rg17Pipe = try context.computePipeline(library: "DetailMask", function: "remove_grain_mode17_u16")

        try context.runCommandBuffer(stage: "DetailMask.morphology") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }

            var size = PlaneSizeMetal(width: UInt32(width), height: UInt32(height))
            var countU = UInt32(pixelCount)

            func dispatch2D(_ pipe: any MTLComputePipelineState) {
                let tg = GPUContext.threadgroupSize2D(for: pipe, width: width, height: height)
                enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tg)
                enc.memoryBarrier(scope: .buffers)
            }

            // --- Retinex branch ---
            // scratchA = sub_saturate(blurRet, ret)
            enc.setComputePipelineState(subPipe)
            enc.setBuffer(blurRetBuf, offset: 0, index: 0)
            enc.setBuffer(retBuf, offset: 0, index: 1)
            enc.setBuffer(scratchA, offset: 0, index: 2)
            enc.setBytes(&countU, length: 4, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: subPipe, count: pixelCount)
            enc.memoryBarrier(scope: .buffers)

            // scratchB = deflate(scratchA)  [blur_ret_diff]
            enc.setComputePipelineState(deflatePipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchB, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            dispatch2D(deflatePipe)

            // scratchC = box_blur(scratchB, radius=4) via scratchA temp
            var box4 = BoxBlurParamsMetal(width: UInt32(width), height: UInt32(height), radius: 4)
            enc.setComputePipelineState(boxHPipe)
            enc.setBuffer(scratchB, offset: 0, index: 0)
            enc.setBuffer(scratchA, offset: 0, index: 1)
            enc.setBytes(&box4, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
            dispatch2D(boxHPipe)

            enc.setComputePipelineState(boxVPipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchC, offset: 0, index: 1)
            enc.setBytes(&box4, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
            dispatch2D(boxVPipe)

            // scratchA = binarize(max(scratchB, scratchC), brz0)
            var thr0 = brz0Threshold
            enc.setComputePipelineState(maxBrzPipe)
            enc.setBuffer(scratchB, offset: 0, index: 0)
            enc.setBuffer(scratchC, offset: 0, index: 1)
            enc.setBuffer(scratchA, offset: 0, index: 2)
            enc.setBytes(&countU, length: 4, index: 3)
            enc.setBytes(&thr0, length: 4, index: 4)
            Self.dispatch1D(encoder: enc, pipeline: maxBrzPipe, count: pixelCount)
            enc.memoryBarrier(scope: .buffers)

            // Morpho.closing(radius=3): 3x Maximum then 3x Minimum -> retBranchOut
            var cur = scratchA
            var nxt = scratchB
            enc.setComputePipelineState(maxPipe)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            for _ in 0..<3 {
                enc.setBuffer(cur, offset: 0, index: 0)
                enc.setBuffer(nxt, offset: 0, index: 1)
                dispatch2D(maxPipe)
                swap(&cur, &nxt)
            }
            enc.setComputePipelineState(minPipe)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            for i in 0..<3 {
                let target = (i == 2) ? retBranchOut : nxt
                enc.setBuffer(cur, offset: 0, index: 0)
                enc.setBuffer(target, offset: 0, index: 1)
                dispatch2D(minPipe)
                if i < 2 {
                    swap(&cur, &nxt)
                }
            }

            // --- Prewitt branch ---
            // scratchA = Prewitt.edgemask(clip_y, brz1, brz1) [pre-binarized]
            var thr1 = brz1Threshold
            enc.setComputePipelineState(prewittPipe)
            enc.setBuffer(luma16Buf, offset: 0, index: 0)
            enc.setBuffer(scratchA, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            enc.setBytes(&thr1, length: 4, index: 3)
            dispatch2D(prewittPipe)

            // scratchB = deflate(scratchA)
            enc.setComputePipelineState(deflatePipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchB, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            dispatch2D(deflatePipe)

            // scratchA = inflate(scratchB)
            enc.setComputePipelineState(inflatePipe)
            enc.setBuffer(scratchB, offset: 0, index: 0)
            enc.setBuffer(scratchA, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            dispatch2D(inflatePipe)

            // scratchB = binarize_mask(scratchA, brz1)
            enc.setComputePipelineState(brzPipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchB, offset: 0, index: 1)
            enc.setBytes(&countU, length: 4, index: 2)
            enc.setBytes(&thr1, length: 4, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: brzPipe, count: pixelCount)
            enc.memoryBarrier(scope: .buffers)

            // Morpho.closing(radius=2): 2x Maximum then 2x Minimum -> prewittBranchOut
            cur = scratchB
            nxt = scratchA
            enc.setComputePipelineState(maxPipe)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            for _ in 0..<2 {
                enc.setBuffer(cur, offset: 0, index: 0)
                enc.setBuffer(nxt, offset: 0, index: 1)
                dispatch2D(maxPipe)
                swap(&cur, &nxt)
            }
            enc.setComputePipelineState(minPipe)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            for i in 0..<2 {
                let target = (i == 1) ? prewittBranchOut : nxt
                enc.setBuffer(cur, offset: 0, index: 0)
                enc.setBuffer(target, offset: 0, index: 1)
                dispatch2D(minPipe)
                if i < 1 {
                    swap(&cur, &nxt)
                }
            }

            // --- Merge & RemoveGrain(mode=17) ---
            // scratchA = add_saturate(retBranchOut, prewittBranchOut)
            enc.setComputePipelineState(addPipe)
            enc.setBuffer(retBranchOut, offset: 0, index: 0)
            enc.setBuffer(prewittBranchOut, offset: 0, index: 1)
            enc.setBuffer(scratchA, offset: 0, index: 2)
            enc.setBytes(&countU, length: 4, index: 3)
            Self.dispatch1D(encoder: enc, pipeline: addPipe, count: pixelCount)
            enc.memoryBarrier(scope: .buffers)

            // scratchB = RemoveGrain(mode=17)(scratchA)
            enc.setComputePipelineState(rg17Pipe)
            enc.setBuffer(scratchA, offset: 0, index: 0)
            enc.setBuffer(scratchB, offset: 0, index: 1)
            enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
            dispatch2D(rg17Pipe)

            if configuration.applyTrailingDilateAndBoxBlur {
                // scratchA = Maximum(scratchB)
                enc.setComputePipelineState(maxPipe)
                enc.setBuffer(scratchB, offset: 0, index: 0)
                enc.setBuffer(scratchA, offset: 0, index: 1)
                enc.setBytes(&size, length: MemoryLayout<PlaneSizeMetal>.size, index: 2)
                dispatch2D(maxPipe)

                // scratchB = BoxBlur(hradius=1, vradius=1)(scratchA) via scratchC temp
                var box1 = BoxBlurParamsMetal(width: UInt32(width), height: UInt32(height), radius: 1)
                enc.setComputePipelineState(boxHPipe)
                enc.setBuffer(scratchA, offset: 0, index: 0)
                enc.setBuffer(scratchC, offset: 0, index: 1)
                enc.setBytes(&box1, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
                dispatch2D(boxHPipe)

                enc.setComputePipelineState(boxVPipe)
                enc.setBuffer(scratchC, offset: 0, index: 0)
                enc.setBuffer(scratchB, offset: 0, index: 1)
                enc.setBytes(&box1, length: MemoryLayout<BoxBlurParamsMetal>.size, index: 2)
                dispatch2D(boxVPipe)
            }

            enc.endEncoding()
        }

        return scratchB
    }

    private func runGaussBlurU16(
        src: any MTLBuffer,
        width: Int,
        height: Int,
        sigma: Float
    ) throws -> any MTLBuffer {
        guard sigma > 0 else {
            let byteCount = width * height * 2
            let copy = try context.makeSharedBuffer(length: byteCount)
            copy.contents().copyMemory(from: src.contents(), byteCount: byteCount)
            return copy
        }
        let radius = max(1, Int(ceil(Double(sigma) * 6.0 + 1.0)) / 2)
        let tmpBuf = try context.makeSharedBuffer(length: width * height * 4)
        let dstBuf = try context.makeSharedBuffer(length: width * height * 2)

        let hPipe = try context.computePipeline(library: "DetailMask", function: "gauss_blur_u16_to_f32_h")
        let vPipe = try context.computePipeline(library: "DetailMask", function: "gauss_blur_f32_to_u16_v")
        var params = GaussParamsMetal(width: UInt32(width), height: UInt32(height), sigma: sigma, radius: Int32(radius))

        try context.runCommandBuffer(stage: "DetailMask.gaussBlurU16") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(hPipe)
            enc.setBuffer(src, offset: 0, index: 0)
            enc.setBuffer(tmpBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<GaussParamsMetal>.size, index: 2)
            let tgH = GPUContext.threadgroupSize2D(for: hPipe, width: width, height: height)
            enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tgH)
            enc.memoryBarrier(scope: .buffers)

            enc.setComputePipelineState(vPipe)
            enc.setBuffer(tmpBuf, offset: 0, index: 0)
            enc.setBuffer(dstBuf, offset: 0, index: 1)
            enc.setBytes(&params, length: MemoryLayout<GaussParamsMetal>.size, index: 2)
            let tgV = GPUContext.threadgroupSize2D(for: vPipe, width: width, height: height)
            enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tgV)
            enc.endEncoding()
        }
        return dstBuf
    }

    /// Mirrors `vsrgtools.gauss_blur(..., _fast=True)`:
    /// `Bilinear` downscale to `(wdown, hdown)` followed by `Gaussian(sigma=0.9, taps=3)` upscale back to `(W, H)`.
    private func runFastGaussBlurF32(
        src: any MTLBuffer,
        width: Int,
        height: Int,
        sigma: Float
    ) throws -> any MTLBuffer {
        // Match Python's banker's rounding: round(max(round(dim / sigma), 2) / 2) * 2
        let wDown = Self.fastDownscaleDim(width, sigma: Double(sigma))
        let hDown = Self.fastDownscaleDim(height, sigma: Double(sigma))

        let downTemp = try context.makeSharedBuffer(length: wDown * height * 4)
        let downFull = try context.makeSharedBuffer(length: wDown * hDown * 4)
        let upTemp = try context.makeSharedBuffer(length: width * hDown * 4)
        let upFull = try context.makeSharedBuffer(length: width * height * 4)

        let downH = try context.computePipeline(library: "DetailMask", function: "bilinear_downscale_f32_h")
        let downV = try context.computePipeline(library: "DetailMask", function: "bilinear_downscale_f32_v")
        let upH = try context.computePipeline(library: "DetailMask", function: "gaussian_upscale_f32_h")
        let upV = try context.computePipeline(library: "DetailMask", function: "gaussian_upscale_f32_v")

        let sigmaConst: Float = 0.9
        let taps: Int32 = Int32(Int(ceil(Double(sigmaConst) * 6.0 + 1.0)) / 2) // 3

        var downParams = ResampleParamsMetal(
            srcWidth: UInt32(width),
            srcHeight: UInt32(height),
            dstWidth: UInt32(wDown),
            dstHeight: UInt32(hDown),
            sigma: sigmaConst,
            taps: taps
        )
        var upParams = ResampleParamsMetal(
            srcWidth: UInt32(wDown),
            srcHeight: UInt32(hDown),
            dstWidth: UInt32(width),
            dstHeight: UInt32(height),
            sigma: sigmaConst,
            taps: taps
        )

        try context.runCommandBuffer(stage: "DetailMask.fastGaussRetinex") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DetailMask", reason: "No compute encoder.")
            }

            // Bilinear downscale H: (width x height) -> (wDown x height)
            enc.setComputePipelineState(downH)
            enc.setBuffer(src, offset: 0, index: 0)
            enc.setBuffer(downTemp, offset: 0, index: 1)
            enc.setBytes(&downParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: wDown, height: height, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: downH, width: wDown, height: height)
            )
            enc.memoryBarrier(scope: .buffers)

            // Bilinear downscale V: (wDown x height) -> (wDown x hDown)
            enc.setComputePipelineState(downV)
            enc.setBuffer(downTemp, offset: 0, index: 0)
            enc.setBuffer(downFull, offset: 0, index: 1)
            enc.setBytes(&downParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: wDown, height: hDown, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: downV, width: wDown, height: hDown)
            )
            enc.memoryBarrier(scope: .buffers)

            // Gaussian(0.9, taps=3) upscale H: (wDown x hDown) -> (width x hDown)
            enc.setComputePipelineState(upH)
            enc.setBuffer(downFull, offset: 0, index: 0)
            enc.setBuffer(upTemp, offset: 0, index: 1)
            enc.setBytes(&upParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: width, height: hDown, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: upH, width: width, height: hDown)
            )
            enc.memoryBarrier(scope: .buffers)

            // Gaussian(0.9, taps=3) upscale V: (width x hDown) -> (width x height)
            enc.setComputePipelineState(upV)
            enc.setBuffer(upTemp, offset: 0, index: 0)
            enc.setBuffer(upFull, offset: 0, index: 1)
            enc.setBytes(&upParams, length: MemoryLayout<ResampleParamsMetal>.size, index: 2)
            enc.dispatchThreads(
                MTLSize(width: width, height: height, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: upV, width: width, height: height)
            )
            enc.endEncoding()
        }

        return upFull
    }

    /// Computes the downscaled Retinex dimension matching `vsrgtools.gauss_blur(..., _fast=True)` banker's rounding.
    public static func fastDownscaleDim(_ dim: Int, sigma: Double) -> Int {
        guard sigma > 0 else { return max(2, dim) }
        let ratio = (Double(dim) / sigma).rounded(.toNearestOrEven)
        let clamped = max(ratio, 2.0)
        return max(2, Int((clamped / 2.0).rounded(.toNearestOrEven)) * 2)
    }

    private static func statsU16(buffer: any MTLBuffer, count: Int) -> (min: Float, max: Float, avg: Float) {
        guard count > 0 else { return (0, 0, 0) }
        let ptr = buffer.contents().assumingMemoryBound(to: UInt16.self)
        var minVal: UInt16 = .max
        var maxVal: UInt16 = .min
        var sum: UInt64 = 0
        for i in 0..<count {
            let v = ptr[i]
            if v < minVal { minVal = v }
            if v > maxVal { maxVal = v }
            sum &+= UInt64(v)
        }
        return (Float(minVal), Float(maxVal), Float(Double(sum) / Double(count)))
    }

    private static func minMaxF32(buffer: any MTLBuffer, count: Int) -> (min: Float, max: Float) {
        guard count > 0 else { return (0, 0) }
        let ptr = buffer.contents().assumingMemoryBound(to: Float.self)
        var minVal: Float = 0
        var maxVal: Float = 0
        vDSP_minv(ptr, 1, &minVal, vDSP_Length(count))
        vDSP_maxv(ptr, 1, &maxVal, vDSP_Length(count))
        return (minVal, maxVal)
    }

    private static func histogramQuantiles(
        histBuf: any MTLBuffer,
        bins: Int,
        totalPixels: Int,
        lowerThr: Float,
        upperThr: Float
    ) -> (min: Float, max: Float) {
        let hist = histBuf.contents().assumingMemoryBound(to: UInt32.self)
        let lowLimit = UInt64(Double(totalPixels) * Double(lowerThr))
        let highLimit = UInt64(Double(totalPixels) * Double(upperThr))

        var acc: UInt64 = 0
        var minBin = 0
        for i in 0..<bins {
            acc += UInt64(hist[i])
            if acc > lowLimit {
                minBin = i
                break
            }
        }

        acc = 0
        var maxBin = bins - 1
        for i in stride(from: bins - 1, through: 0, by: -1) {
            acc += UInt64(hist[i])
            if acc > highLimit {
                maxBin = i
                break
            }
        }

        let scale = 1.0 / Float(bins - 1)
        return (Float(minBin) * scale, Float(maxBin) * scale)
    }

    private static func dispatch1D(
        encoder: any MTLComputeCommandEncoder,
        pipeline: any MTLComputePipelineState,
        count: Int
    ) {
        let tgW = min(pipeline.maxTotalThreadsPerThreadgroup, max(1, count))
        encoder.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
        )
    }
}
