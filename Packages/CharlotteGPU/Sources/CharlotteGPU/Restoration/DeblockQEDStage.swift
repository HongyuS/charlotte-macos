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
            let frame16 = frame.promotedTo16Bit()

            let yOut = try processPlane16(
                planeData: frame16.yPlane,
                width: frame16.width,
                height: frame16.height,
                isChroma: false
            )
            let uOut = try processPlane16(
                planeData: frame16.uPlane,
                width: frame16.chromaWidth,
                height: frame16.chromaHeight,
                isChroma: true
            )
            let vOut = try processPlane16(
                planeData: frame16.vPlane,
                width: frame16.chromaWidth,
                height: frame16.chromaHeight,
                isChroma: true
            )

            return try YUV420Frame(
                width: frame16.width,
                height: frame16.height,
                format: .yuv420p16,
                colorMetadata: frame16.colorMetadata,
                yPlane: yOut,
                uPlane: uOut,
                vPlane: vOut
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

        // Chroma override modes (chroma_mode == 1 -> normal directly; chroma_mode == 2 -> strong directly).
        if isChroma && configuration.chromaMode == 1 {
            return try runDeblock16(origBuf: origBuf, width: width, height: height, thresholds: normalThresholds)
        }
        if isChroma && configuration.chromaMode == 2 {
            return try runDeblock16(origBuf: origBuf, width: width, height: height, thresholds: strongThresholds)
        }

        let normalIsNoOp = (normalThresholds.alpha == 0 && normalThresholds.beta == 0)
        let strongIsNoOp = (strongThresholds.alpha == 0 && strongThresholds.beta == 0)

        if normalIsNoOp && strongIsNoOp {
            let copy = try context.makeSharedBuffer(length: byteCount)
            copy.contents().copyMemory(from: origBuf.contents(), byteCount: byteCount)
            return copy
        }

        let normalBuf: any MTLBuffer
        if normalIsNoOp {
            normalBuf = origBuf
        } else {
            normalBuf = try runDeblock16(origBuf: origBuf, width: width, height: height, thresholds: normalThresholds)
        }

        let dstBuf = try context.makeSharedBuffer(length: byteCount)

        if strongIsNoOp {
            let mergePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_merge_border_16")
            var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
            try context.runCommandBuffer(stage: "DeblockQED.mergeBorder") { cmdBuf in
                guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                    throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
                }
                enc.setComputePipelineState(mergePipe)
                enc.setBuffer(origBuf, offset: 0, index: 0)
                enc.setBuffer(normalBuf, offset: 0, index: 1)
                enc.setBuffer(dstBuf, offset: 0, index: 2)
                enc.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
                let tg = GPUContext.threadgroupSize2D(for: mergePipe, width: width, height: height)
                enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: tg)
                enc.endEncoding()
            }
            return dstBuf
        }

        // General quant2 > 0 path with 8x8 DCT interior filtering.
        let strongBuf = try runDeblock16(origBuf: origBuf, width: width, height: height, thresholds: strongThresholds)
        let dctPipe = try context.computePipeline(library: "DeblockQED", function: "deblock_qed_dct_block_16")
        var size = SIMD2<UInt32>(UInt32(width), UInt32(height))
        let gridW = (width + 7) / 8
        let gridH = (height + 7) / 8
        try context.runCommandBuffer(stage: "DeblockQED.dctInterior") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(dctPipe)
            enc.setBuffer(origBuf, offset: 0, index: 0)
            enc.setBuffer(normalBuf, offset: 0, index: 1)
            enc.setBuffer(strongBuf, offset: 0, index: 2)
            enc.setBuffer(dstBuf, offset: 0, index: 3)
            enc.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.size, index: 4)
            let tg = GPUContext.threadgroupSize2D(for: dctPipe, width: gridW, height: gridH)
            enc.dispatchThreads(MTLSize(width: gridW, height: gridH, depth: 1), threadsPerThreadgroup: tg)
            enc.endEncoding()
        }
        return dstBuf
    }

    private func runDeblock16(
        origBuf: any MTLBuffer,
        width: Int,
        height: Int,
        thresholds: (alpha: Int32, beta: Int32, c0: Int32)
    ) throws -> any MTLBuffer {
        let byteCount = width * height * 2
        let workBuf = try context.makeSharedBuffer(length: byteCount)
        workBuf.contents().copyMemory(from: origBuf.contents(), byteCount: byteCount)

        if thresholds.alpha == 0 && thresholds.beta == 0 {
            return workBuf
        }

        let blocksX = (width + 3) / 4
        let blocksY = (height + 3) / 4
        guard blocksX > 0, blocksY > 0 else { return workBuf }

        let wavePipe = try context.computePipeline(library: "DeblockQED", function: "deblock_wavefront_16")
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

        let maxDiag = 2 * (blocksY - 1) + (blocksX - 1)
        let maxThreadWidth = max(1, min(wavePipe.maxTotalThreadsPerThreadgroup, 256))

        try context.runCommandBuffer(stage: "DeblockQED.wavefront") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "DeblockQED", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(wavePipe)
            enc.setBuffer(workBuf, offset: 0, index: 0)
            enc.setBytes(&params, length: MemoryLayout<DeblockParamsMetal>.size, index: 1)

            for d in 0...maxDiag {
                // bx = d - 2*by must satisfy 0 <= bx < blocksX and 0 <= by < blocksY:
                // 2*by >= d - (blocksX - 1)  =>  by >= ceil((d - blocksX + 1) / 2)
                // 2*by <= d                  =>  by <= d / 2
                let rawMin = d - (blocksX - 1)
                let minBy = max(0, rawMin > 0 ? (rawMin + 1) / 2 : 0)
                let maxBy = min(blocksY - 1, d / 2)
                if minBy > maxBy { continue }
                let count = maxBy - minBy + 1

                var diagU = UInt32(d)
                var minByU = UInt32(minBy)
                enc.setBytes(&diagU, length: MemoryLayout<UInt32>.size, index: 2)
                enc.setBytes(&minByU, length: MemoryLayout<UInt32>.size, index: 3)

                let tgW = min(maxThreadWidth, count)
                enc.dispatchThreads(
                    MTLSize(width: count, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
                )
                enc.memoryBarrier(scope: .buffers)
            }
            enc.endEncoding()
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
}
