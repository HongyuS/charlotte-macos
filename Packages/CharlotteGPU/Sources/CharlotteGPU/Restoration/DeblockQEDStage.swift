// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal

/// Configuration for ``DeblockQEDStage``, defaulting to upstream `vs/default.py` parameters.
public struct DeblockQEDConfiguration: Sendable, Equatable {
    /// Border deblocking quantizer (`0...51`).
    public var quant1: Int
    /// Interior DCT-filtered deblocking quantizer (`0...51`; `0` disables interior deblocking cleanly).
    public var quant2: Int
    /// Alpha offset for `quant1`.
    public var aOffset1: Int
    /// Beta offset for `quant1`.
    public var bOffset1: Int
    /// Alpha offset for `quant2`.
    public var aOffset2: Int
    /// Beta offset for `quant2`.
    public var bOffset2: Int
    /// Chroma handling (`0` = QED border mask on Y/U/V, `1` = normal deblock on U/V, `2` = strong deblock on U/V).
    public var chromaMode: Int

    public init(
        quant1: Int = 24,
        quant2: Int = 0,
        aOffset1: Int = 1,
        bOffset1: Int = 2,
        aOffset2: Int = 1,
        bOffset2: Int = 2,
        chromaMode: Int = 0
    ) {
        self.quant1 = quant1
        self.quant2 = quant2
        self.aOffset1 = aOffset1
        self.bOffset1 = bOffset1
        self.aOffset2 = aOffset2
        self.bOffset2 = bOffset2
        self.chromaMode = chromaMode
    }

    /// Upstream Charlotte `vs/default.py` preset: `deblock_qed(quant=(24, 0), alpha=(1, 1), beta=(2, 2), chroma_mode=0)`.
    public static let charlotteDefault = DeblockQEDConfiguration()
}

/// Faithful Metal port of `vsdenoise.deblock_qed` + `VapourSynth-Deblock` sequential 4×4 H.264 loop filter.
///
/// Uses diagonal wavefront scheduling (`d = 2 * by + bx`) so every 4×4 block executes `HorEdge` followed by
/// `VerEdge` in the exact in-place dependency order of `VapourSynth-Deblock`.
public final class DeblockQEDStage: Sendable {
    private let context: GPUContext
    public let configuration: DeblockQEDConfiguration

    // ITU-T H.264 §8.7.2 Table 8-16 / VapourSynth-Deblock lookup tables (52 entries, indices 0...51).
    private static let alphas: [Int32] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        4, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 17, 20, 22, 25, 28,
        32, 36, 40, 45, 50, 56, 63, 71, 80, 90, 101, 113, 127, 144, 162, 182,
        203, 226, 255, 255,
    ]

    private static let betas: [Int32] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 6, 6, 7, 7, 8, 8,
        9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16,
        17, 17, 18, 18,
    ]

    private static let cs: [Int32] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2,
        2, 2, 2, 3, 3, 3, 4, 4, 5, 5, 6, 7, 8, 8, 10, 11,
        12, 13, 15, 17,
    ]

    private struct DeblockParamsMetal {
        var width: UInt32
        var height: UInt32
        var blocksX: UInt32
        var blocksY: UInt32
        var alpha: Int32
        var beta: Int32
        var c0: Int32
        var one: Int32
        var peak: Int32
    }

    public init(context: GPUContext, configuration: DeblockQEDConfiguration = .charlotteDefault) {
        self.context = context
        self.configuration = configuration
    }

    /// Applies `DeblockQED` to a ``YUV420Frame``, promoting to 16-bit `YUV420P16` if needed.
    public func process(frame: YUV420Frame) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let w = frame.width
            let h = frame.height
            let cw = frame.chromaWidth
            let ch = frame.chromaHeight

            let yOutBuf = try context.makeSharedBuffer(length: w * h * 2)
            let uOutBuf = try context.makeSharedBuffer(length: cw * ch * 2)
            let vOutBuf = try context.makeSharedBuffer(length: cw * ch * 2)

            let rawY = try context.makeSharedBuffer(from: frame.yPlane)
            let rawU = try context.makeSharedBuffer(from: frame.uPlane)
            let rawV = try context.makeSharedBuffer(from: frame.vPlane)

            let origY: any MTLBuffer
            let origU: any MTLBuffer
            let origV: any MTLBuffer
            if frame.format == .yuv420p16 {
                origY = rawY
                origU = rawU
                origV = rawV
            } else {
                origY = try context.makePrivateBuffer(length: w * h * 2)
                origU = try context.makePrivateBuffer(length: cw * ch * 2)
                origV = try context.makePrivateBuffer(length: cw * ch * 2)
            }

            try context.runCommandBuffer(stage: "DeblockQED.process") { cmdBuf in
                guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
                }
                if frame.format != .yuv420p16 {
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawY, dstBuf: origY, count: w * h,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: false
                    )
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawU, dstBuf: origU, count: cw * ch,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: true
                    )
                    try context.encodePromotePlaneTo16Bit(
                        encoder: enc, srcBuf: rawV, dstBuf: origV, count: cw * ch,
                        format: frame.format, range: frame.colorMetadata.range, isChroma: true
                    )
                    enc.memoryBarrier(scope: .buffers)
                }

                let (debY, debU, debV) = try encodePlanes16(
                    into: enc,
                    origY: origY,
                    origU: origU,
                    origV: origV,
                    width: w,
                    height: h,
                    chromaWidth: cw,
                    chromaHeight: ch,
                    outputY: yOutBuf,
                    outputU: uOutBuf,
                    outputV: vOutBuf
                )

                // If a no-op path returned origY/U/V instead of writing into yOutBuf/uOutBuf/vOutBuf, copy on GPU.
                let copyPipe = try context.computePipeline(library: "Resampling", function: "copy_u16")
                func copyIfAliased(_ src: any MTLBuffer, to dst: any MTLBuffer, count: Int) {
                    if src !== dst {
                        var c = UInt32(count)
                        enc.setComputePipelineState(copyPipe)
                        enc.setBuffer(src, offset: 0, index: 0)
                        enc.setBuffer(dst, offset: 0, index: 1)
                        enc.setBytes(&c, length: 4, index: 2)
                        GPUContext.dispatch1D(encoder: enc, pipeline: copyPipe, count: count)
                    }
                }
                copyIfAliased(debY, to: yOutBuf, count: w * h)
                copyIfAliased(debU, to: uOutBuf, count: cw * ch)
                copyIfAliased(debV, to: vOutBuf, count: cw * ch)
                enc.endEncoding()
            }

            return try YUV420Frame(
                width: w,
                height: h,
                format: .yuv420p16,
                colorMetadata: frame.colorMetadata,
                yPlane: Data(bytes: yOutBuf.contents(), count: w * h * 2),
                uPlane: Data(bytes: uOutBuf.contents(), count: cw * ch * 2),
                vPlane: Data(bytes: vOutBuf.contents(), count: cw * ch * 2)
            )
        }
    }

    internal func processPlane16(
        planeData: Data,
        width: Int,
        height: Int,
        isChroma: Bool
    ) throws -> Data {
        try autoreleasepool {
            let byteCount = width * height * 2
            let origBuf = try context.makeSharedBuffer(from: planeData)
            let outBuf = try processPlaneBuffer16(origBuf: origBuf, width: width, height: height, isChroma: isChroma)
            return Data(bytes: outBuf.contents(), count: byteCount)
        }
    }

    internal func processPlaneBuffer16(
        origBuf: any MTLBuffer,
        width: Int,
        height: Int,
        isChroma: Bool
    ) throws -> any MTLBuffer {
        let byteCount = width * height * 2
        let dstBuf = try context.makeSharedBuffer(length: byteCount)
        try context.runCommandBuffer(stage: "DeblockQED.plane") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
            }
            let result = try encodePlane16(
                into: enc,
                origBuf: origBuf,
                width: width,
                height: height,
                isChroma: isChroma,
                outputBuf: dstBuf
            )
            if result !== dstBuf {
                let copyPipe = try context.computePipeline(library: "Resampling", function: "copy_u16")
                var c = UInt32(width * height)
                enc.setComputePipelineState(copyPipe)
                enc.setBuffer(result, offset: 0, index: 0)
                enc.setBuffer(dstBuf, offset: 0, index: 1)
                enc.setBytes(&c, length: 4, index: 2)
                GPUContext.dispatch1D(encoder: enc, pipeline: copyPipe, count: width * height)
            }
            enc.endEncoding()
        }
        return dstBuf
    }

    /// Encodes `DeblockQED` for all 3 planes (`Y`, `U`, `V`) into an existing compute encoder.
    ///
    /// On the default `chromaMode == 0, quant2 == 0` path, interleaves `Y`, `U`, and `V` diagonal wavefronts
    /// so all three planes share a single `memoryBarrier(scope: .buffers)` per diagonal and execute concurrently.
    internal func encodePlanes16(
        into encoder: any MTLComputeCommandEncoder,
        origY: any MTLBuffer,
        origU: any MTLBuffer,
        origV: any MTLBuffer,
        width: Int,
        height: Int,
        chromaWidth: Int,
        chromaHeight: Int,
        outputY: (any MTLBuffer)? = nil,
        outputU: (any MTLBuffer)? = nil,
        outputV: (any MTLBuffer)? = nil
    ) throws -> (y: any MTLBuffer, u: any MTLBuffer, v: any MTLBuffer) {
        let normalThresholds = Self.resolveThresholds(
            quant: configuration.quant1,
            aOffset: configuration.aOffset1,
            bOffset: configuration.bOffset1
        )
        let strongThresholds = Self.resolveThresholds(
            quant: configuration.quant2,
            aOffset: configuration.aOffset2,
            bOffset: configuration.bOffset2
        )
        let normalIsNoOp = (normalThresholds.alpha == 0 && normalThresholds.beta == 0)
        let strongIsNoOp = (strongThresholds.alpha == 0 && strongThresholds.beta == 0)

        if configuration.chromaMode == 0 && !normalIsNoOp && strongIsNoOp {
            let yCount = width * height
            let uvCount = chromaWidth * chromaHeight
            let workY = try context.makePrivateBuffer(length: yCount * 2)
            let workU = try context.makePrivateBuffer(length: uvCount * 2)
            let workV = try context.makePrivateBuffer(length: uvCount * 2)

            let copyPipe = try context.computePipeline(library: "Resampling", function: "copy_u16")
            encoder.setComputePipelineState(copyPipe)
            var yCountU = UInt32(yCount)
            encoder.setBuffer(origY, offset: 0, index: 0)
            encoder.setBuffer(workY, offset: 0, index: 1)
            encoder.setBytes(&yCountU, length: 4, index: 2)
            GPUContext.dispatch1D(encoder: encoder, pipeline: copyPipe, count: yCount)

            var uvCountU = UInt32(uvCount)
            encoder.setBuffer(origU, offset: 0, index: 0)
            encoder.setBuffer(workU, offset: 0, index: 1)
            encoder.setBytes(&uvCountU, length: 4, index: 2)
            GPUContext.dispatch1D(encoder: encoder, pipeline: copyPipe, count: uvCount)

            encoder.setBuffer(origV, offset: 0, index: 0)
            encoder.setBuffer(workV, offset: 0, index: 1)
            encoder.setBytes(&uvCountU, length: 4, index: 2)
            GPUContext.dispatch1D(encoder: encoder, pipeline: copyPipe, count: uvCount)
            encoder.memoryBarrier(scope: .buffers)

            // Fast path: when blocksY <= maxTotalThreadsPerThreadgroup (<= 1024, covering up to 4096px height),
            // execute all diagonals for Y, U, and V concurrently in 3 single-threadgroup launches with on-chip
            // threadgroup_barrier(mem_flags::mem_device) instead of 1000+ global command-encoder barriers.
            let bxY = (width + 3) / 4
            let byY = (height + 3) / 4
            let bxUV = (chromaWidth + 3) / 4
            let byUV = (chromaHeight + 3) / 4

            let tgPipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_tg_16")
            if byY > 0 && bxY > 0 && byY <= tgPipe.maxTotalThreadsPerThreadgroup
                && byUV > 0 && bxUV > 0 && byUV <= tgPipe.maxTotalThreadsPerThreadgroup {
                var paramsY = DeblockParamsMetal(
                    width: UInt32(width), height: UInt32(height),
                    blocksX: UInt32(bxY), blocksY: UInt32(byY),
                    alpha: normalThresholds.alpha, beta: normalThresholds.beta, c0: normalThresholds.c0,
                    one: 1 << 8, peak: 65535
                )
                var paramsUV = DeblockParamsMetal(
                    width: UInt32(chromaWidth), height: UInt32(chromaHeight),
                    blocksX: UInt32(bxUV), blocksY: UInt32(byUV),
                    alpha: normalThresholds.alpha, beta: normalThresholds.beta, c0: normalThresholds.c0,
                    one: 1 << 8, peak: 65535
                )
                let oneGroup = MTLSize(width: 1, height: 1, depth: 1)
                encoder.setComputePipelineState(tgPipe)

                encoder.setBuffer(workY, offset: 0, index: 0)
                encoder.setBytes(&paramsY, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                encoder.dispatchThreadgroups(oneGroup, threadsPerThreadgroup: MTLSize(width: byY, height: 1, depth: 1))

                encoder.setBuffer(workU, offset: 0, index: 0)
                encoder.setBytes(&paramsUV, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                encoder.dispatchThreadgroups(oneGroup, threadsPerThreadgroup: MTLSize(width: byUV, height: 1, depth: 1))

                encoder.setBuffer(workV, offset: 0, index: 0)
                encoder.setBytes(&paramsUV, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                encoder.dispatchThreadgroups(oneGroup, threadsPerThreadgroup: MTLSize(width: byUV, height: 1, depth: 1))

                encoder.memoryBarrier(scope: .buffers)
            } else {
                // Fallback for >4096px vertical height: interleave Y, U, V diagonal wavefronts.
                let maxDiagY = (bxY > 0 && byY > 0) ? (2 * (byY - 1) + (bxY - 1)) : -1
                let maxDiagUV = (bxUV > 0 && byUV > 0) ? (2 * (byUV - 1) + (bxUV - 1)) : -1
                let maxDiag = max(maxDiagY, maxDiagUV)

                if maxDiag >= 0 {
                    let wavePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_16")
                    var paramsY = DeblockParamsMetal(
                        width: UInt32(width), height: UInt32(height),
                        blocksX: UInt32(bxY), blocksY: UInt32(byY),
                        alpha: normalThresholds.alpha, beta: normalThresholds.beta, c0: normalThresholds.c0,
                        one: 1 << 8, peak: 65535
                    )
                    var paramsUV = DeblockParamsMetal(
                        width: UInt32(chromaWidth), height: UInt32(chromaHeight),
                        blocksX: UInt32(bxUV), blocksY: UInt32(byUV),
                        alpha: normalThresholds.alpha, beta: normalThresholds.beta, c0: normalThresholds.c0,
                        one: 1 << 8, peak: 65535
                    )
                    let maxThreadWidth = max(1, min(wavePipe.maxTotalThreadsPerThreadgroup, 256))
                    encoder.setComputePipelineState(wavePipe)

                    for d in 0...maxDiag {
                        var dispatchedAny = false

                        if d <= maxDiagY {
                            let rawMin = d - (bxY - 1)
                            let minBy = max(0, rawMin > 0 ? (rawMin + 1) / 2 : 0)
                            let maxBy = min(byY - 1, d / 2)
                            if minBy <= maxBy {
                                let count = maxBy - minBy + 1
                                var diagU = UInt32(d)
                                var minByU = UInt32(minBy)
                                encoder.setBuffer(workY, offset: 0, index: 0)
                                encoder.setBytes(&paramsY, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                                encoder.setBytes(&diagU, length: 4, index: 2)
                                encoder.setBytes(&minByU, length: 4, index: 3)
                                encoder.dispatchThreads(
                                    MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(maxThreadWidth, count), height: 1, depth: 1)
                                )
                                dispatchedAny = true
                            }
                        }

                        if d <= maxDiagUV {
                            let rawMin = d - (bxUV - 1)
                            let minBy = max(0, rawMin > 0 ? (rawMin + 1) / 2 : 0)
                            let maxBy = min(byUV - 1, d / 2)
                            if minBy <= maxBy {
                                let count = maxBy - minBy + 1
                                var diagU = UInt32(d)
                                var minByU = UInt32(minBy)
                                encoder.setBytes(&paramsUV, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                                encoder.setBytes(&diagU, length: 4, index: 2)
                                encoder.setBytes(&minByU, length: 4, index: 3)

                                encoder.setBuffer(workU, offset: 0, index: 0)
                                encoder.dispatchThreads(
                                    MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(maxThreadWidth, count), height: 1, depth: 1)
                                )

                                encoder.setBuffer(workV, offset: 0, index: 0)
                                encoder.dispatchThreads(
                                    MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(maxThreadWidth, count), height: 1, depth: 1)
                                )
                                dispatchedAny = true
                            }
                        }

                        if dispatchedAny {
                            encoder.memoryBarrier(scope: .buffers)
                        }
                    }
                }
            }

            let dstY = try outputY ?? context.makePrivateBuffer(length: yCount * 2)
            let dstU = try outputU ?? context.makePrivateBuffer(length: uvCount * 2)
            let dstV = try outputV ?? context.makePrivateBuffer(length: uvCount * 2)

            let mergePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_merge_border_16")
            encoder.setComputePipelineState(mergePipe)

            var sizeY = SIMD2<UInt32>(UInt32(width), UInt32(height))
            encoder.setBuffer(origY, offset: 0, index: 0)
            encoder.setBuffer(workY, offset: 0, index: 1)
            encoder.setBuffer(dstY, offset: 0, index: 2)
            encoder.setBytes(&sizeY, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
            encoder.dispatchThreads(
                MTLSize(width: width, height: height, depth: 1),
                threadsPerThreadgroup: GPUContext.threadgroupSize2D(for: mergePipe, width: width, height: height)
            )

            var sizeUV = SIMD2<UInt32>(UInt32(chromaWidth), UInt32(chromaHeight))
            let tgUV = GPUContext.threadgroupSize2D(for: mergePipe, width: chromaWidth, height: chromaHeight)
            let gridUV = MTLSize(width: chromaWidth, height: chromaHeight, depth: 1)

            encoder.setBuffer(origU, offset: 0, index: 0)
            encoder.setBuffer(workU, offset: 0, index: 1)
            encoder.setBuffer(dstU, offset: 0, index: 2)
            encoder.setBytes(&sizeUV, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
            encoder.dispatchThreads(gridUV, threadsPerThreadgroup: tgUV)

            encoder.setBuffer(origV, offset: 0, index: 0)
            encoder.setBuffer(workV, offset: 0, index: 1)
            encoder.setBuffer(dstV, offset: 0, index: 2)
            encoder.setBytes(&sizeUV, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
            encoder.dispatchThreads(gridUV, threadsPerThreadgroup: tgUV)

            encoder.memoryBarrier(scope: .buffers)
            return (dstY, dstU, dstV)
        }

        let debY = try encodePlane16(
            into: encoder, origBuf: origY, width: width, height: height, isChroma: false, outputBuf: outputY
        )
        let debU = try encodePlane16(
            into: encoder, origBuf: origU, width: chromaWidth, height: chromaHeight, isChroma: true, outputBuf: outputU
        )
        let debV = try encodePlane16(
            into: encoder, origBuf: origV, width: chromaWidth, height: chromaHeight, isChroma: true, outputBuf: outputV
        )
        return (debY, debU, debV)
    }

    /// Encodes `DeblockQED` for a single 16-bit plane into an existing compute encoder.
    internal func encodePlane16(
        into encoder: any MTLComputeCommandEncoder,
        origBuf: any MTLBuffer,
        width: Int,
        height: Int,
        isChroma: Bool,
        outputBuf: (any MTLBuffer)? = nil
    ) throws -> any MTLBuffer {
        let byteCount = width * height * 2
        let normalThresholds = Self.resolveThresholds(
            quant: configuration.quant1,
            aOffset: configuration.aOffset1,
            bOffset: configuration.bOffset1
        )
        let strongThresholds = Self.resolveThresholds(
            quant: configuration.quant2,
            aOffset: configuration.aOffset2,
            bOffset: configuration.bOffset2
        )

        if isChroma && configuration.chromaMode == 1 {
            return try encodeDeblock16(
                into: encoder, origBuf: origBuf, width: width, height: height,
                thresholds: normalThresholds, dstBuf: outputBuf
            )
        }
        if isChroma && configuration.chromaMode == 2 {
            return try encodeDeblock16(
                into: encoder, origBuf: origBuf, width: width, height: height,
                thresholds: strongThresholds, dstBuf: outputBuf
            )
        }

        let normalIsNoOp = (normalThresholds.alpha == 0 && normalThresholds.beta == 0)
        let strongIsNoOp = (strongThresholds.alpha == 0 && strongThresholds.beta == 0)

        if normalIsNoOp && strongIsNoOp {
            return origBuf
        }

        let normalBuf: any MTLBuffer
        if normalIsNoOp {
            normalBuf = origBuf
        } else {
            normalBuf = try encodeDeblock16(
                into: encoder, origBuf: origBuf, width: width, height: height, thresholds: normalThresholds
            )
        }

        let dstBuf = try outputBuf ?? context.makePrivateBuffer(length: byteCount)

        if strongIsNoOp {
            let mergePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_merge_border_16")
            var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
            encoder.setComputePipelineState(mergePipe)
            encoder.setBuffer(origBuf, offset: 0, index: 0)
            encoder.setBuffer(normalBuf, offset: 0, index: 1)
            encoder.setBuffer(dstBuf, offset: 0, index: 2)
            encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
            let tg = GPUContext.threadgroupSize2D(for: mergePipe, width: width, height: height)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tg)
            encoder.memoryBarrier(scope: .buffers)
            return dstBuf
        }

        // General quant2 > 0 path with 8x8 DCT interior filtering.
        let strongBuf = try encodeDeblock16(
            into: encoder, origBuf: origBuf, width: width, height: height, thresholds: strongThresholds
        )
        let dctPipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_dct_block_16")
        var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
        let gridW = (width + 7) / 8
        let gridH = (height + 7) / 8
        encoder.setComputePipelineState(dctPipe)
        encoder.setBuffer(origBuf, offset: 0, index: 0)
        encoder.setBuffer(normalBuf, offset: 0, index: 1)
        encoder.setBuffer(strongBuf, offset: 0, index: 2)
        encoder.setBuffer(dstBuf, offset: 0, index: 3)
        encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 4)
        let tg = GPUContext.threadgroupSize2D(for: dctPipe, width: gridW, height: gridH)
        encoder.dispatchThreads(MTLSize(width: gridW, height: gridH, depth: 1), threadsPerThreadgroup: tg)
        encoder.memoryBarrier(scope: .buffers)
        return dstBuf
    }

    private func encodeDeblock16(
        into encoder: any MTLComputeCommandEncoder,
        origBuf: any MTLBuffer,
        width: Int,
        height: Int,
        thresholds: (alpha: Int32, beta: Int32, c0: Int32),
        dstBuf: (any MTLBuffer)? = nil
    ) throws -> any MTLBuffer {
        let count = width * height
        let byteCount = count * 2
        let workBuf = try dstBuf ?? context.makePrivateBuffer(length: byteCount)

        let copyPipe = try context.computePipeline(library: "Resampling", function: "copy_u16")
        var countU = UInt32(count)
        encoder.setComputePipelineState(copyPipe)
        encoder.setBuffer(origBuf, offset: 0, index: 0)
        encoder.setBuffer(workBuf, offset: 0, index: 1)
        encoder.setBytes(&countU, length: 4, index: 2)
        GPUContext.dispatch1D(encoder: encoder, pipeline: copyPipe, count: count)
        encoder.memoryBarrier(scope: .buffers)

        if thresholds.alpha == 0 && thresholds.beta == 0 {
            return workBuf
        }

        let blocksX = (width + 3) / 4
        let blocksY = (height + 3) / 4
        guard blocksX > 0, blocksY > 0 else { return workBuf }

        var params = DeblockParamsMetal(
            width: UInt32(width),
            height: UInt32(height),
            blocksX: UInt32(blocksX),
            blocksY: UInt32(blocksY),
            alpha: thresholds.alpha,
            beta: thresholds.beta,
            c0: thresholds.c0,
            one: 1 << 8,
            peak: 65535
        )

        let tgPipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_tg_16")
        if blocksY <= tgPipe.maxTotalThreadsPerThreadgroup {
            encoder.setComputePipelineState(tgPipe)
            encoder.setBuffer(workBuf, offset: 0, index: 0)
            encoder.setBytes(&params, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
            encoder.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: blocksY, height: 1, depth: 1)
            )
            encoder.memoryBarrier(scope: .buffers)
            return workBuf
        }

        let wavePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_16")
        let maxDiag = 2 * (blocksY - 1) + (blocksX - 1)
        let maxThreadWidth = max(1, min(wavePipe.maxTotalThreadsPerThreadgroup, 256))

        encoder.setComputePipelineState(wavePipe)
        encoder.setBuffer(workBuf, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)

        for d in 0...maxDiag {
            let rawMin = d - (blocksX - 1)
            let minBy = max(0, rawMin > 0 ? (rawMin + 1) / 2 : 0)
            let maxBy = min(blocksY - 1, d / 2)
            if minBy > maxBy { continue }
            let waveCount = maxBy - minBy + 1

            var diagU = UInt32(d)
            var minByU = UInt32(minBy)
            encoder.setBytes(&diagU, length: MemoryLayout<UInt32>.size, index: 2)
            encoder.setBytes(&minByU, length: MemoryLayout<UInt32>.size, index: 3)

            let tgW = min(maxThreadWidth, waveCount)
            encoder.dispatchThreads(
                MTLSize(width: waveCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
            )
            encoder.memoryBarrier(scope: .buffers)
        }

        return workBuf
    }

    private static func resolveThresholds(
        quant: Int,
        aOffset: Int,
        bOffset: Int
    ) -> (alpha: Int32, beta: Int32, c0: Int32) {
        let idxA = min(max(quant + aOffset, 0), 51)
        let idxB = min(max(quant + bOffset, 0), 51)
        return (
            alpha: alphas[idxA] << 8,
            beta: betas[idxB] << 8,
            c0: cs[idxA] << 8
        )
    }

    /// Reference multi-dispatch `deblock_wavefront_16` path retained strictly for bit-exact parity testing
    /// against the single-threadgroup `deblock_wavefront_tg_16` fast path.
    internal func processPlane16MultiDispatchReference(
        planeData: Data,
        width: Int,
        height: Int
    ) throws -> Data {
        try autoreleasepool {
            let count = width * height
            let byteCount = count * 2
            let origBuf = try context.makeSharedBuffer(from: planeData)
            let workBuf = try context.makeSharedBuffer(from: planeData)
            let dstBuf = try context.makeSharedBuffer(length: byteCount)

            let normalThresholds = Self.resolveThresholds(
                quant: configuration.quant1,
                aOffset: configuration.aOffset1,
                bOffset: configuration.bOffset1
            )
            let blocksX = (width + 3) / 4
            let blocksY = (height + 3) / 4
            let wavePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_16")
            let mergePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_merge_border_16")
            var params = DeblockParamsMetal(
                width: UInt32(width), height: UInt32(height),
                blocksX: UInt32(blocksX), blocksY: UInt32(blocksY),
                alpha: normalThresholds.alpha, beta: normalThresholds.beta, c0: normalThresholds.c0,
                one: 1 << 8, peak: 65535
            )
            let maxDiag = 2 * (blocksY - 1) + (blocksX - 1)
            let maxThreadWidth = max(1, min(wavePipe.maxTotalThreadsPerThreadgroup, 256))

            try context.runCommandBuffer(stage: "DeblockQED.wavefrontRef") { cmdBuf in
                guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
                }
                enc.setComputePipelineState(wavePipe)
                enc.setBuffer(workBuf, offset: 0, index: 0)
                enc.setBytes(&params, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)
                for d in 0...maxDiag {
                    let rawMin = d - (blocksX - 1)
                    let minBy = max(0, rawMin > 0 ? (rawMin + 1) / 2 : 0)
                    let maxBy = min(blocksY - 1, d / 2)
                    if minBy > maxBy { continue }
                    let waveCount = maxBy - minBy + 1
                    var diagU = UInt32(d)
                    var minByU = UInt32(minBy)
                    enc.setBytes(&diagU, length: 4, index: 2)
                    enc.setBytes(&minByU, length: 4, index: 3)
                    enc.dispatchThreads(
                        MTLSize(width: waveCount, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: min(maxThreadWidth, waveCount), height: 1, depth: 1)
                    )
                    enc.memoryBarrier(scope: .buffers)
                }

                var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
                enc.setComputePipelineState(mergePipe)
                enc.setBuffer(origBuf, offset: 0, index: 0)
                enc.setBuffer(workBuf, offset: 0, index: 1)
                enc.setBuffer(dstBuf, offset: 0, index: 2)
                enc.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
                let tg = GPUContext.threadgroupSize2D(for: mergePipe, width: width, height: height)
                enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tg)
                enc.endEncoding()
            }
            return Data(bytes: dstBuf.contents(), count: byteCount)
        }
    }
}
