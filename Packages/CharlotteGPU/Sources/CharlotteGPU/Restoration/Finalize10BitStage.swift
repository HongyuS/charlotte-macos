// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal

/// Configuration for ``Finalize10BitStage``.
public struct Finalize10BitConfiguration: Sendable, Equatable {
    /// Applies uniform `RANDOM` dithering (`vszip.Dither(RANDOM)` equivalent) when down-quantizing 16-bit -> 10-bit.
    public var enableRandomDither: Bool
    /// Clamps 10-bit output to TV limited range (`[64, 940]` Y, `[64, 960]` UV).
    /// When `false`, clamps to `[0, 1023]` matching `vstools.finalize_clip(bits=10, clamp_tv_range=False)`.
    public var clampToLimitedRange: Bool

    public init(
        enableRandomDither: Bool = true,
        clampToLimitedRange: Bool = true
    ) {
        self.enableRandomDither = enableRandomDither
        self.clampToLimitedRange = clampToLimitedRange
    }

    /// Default configuration enabling `RANDOM` dithering and TV limited-range clamping (`[64, 940]` Y, `[64, 960]` UV).
    public static let charlotteDefault = Finalize10BitConfiguration(
        enableRandomDither: true,
        clampToLimitedRange: true
    )
}

/// Metal implementation of `std.MaskedMerge` (luma-only detail preservation) and 16-bit -> 10-bit finalization
/// with `RANDOM` dithering and TV limited-range limiting.
public final class Finalize10BitStage: Sendable {
    private let context: GPUContext
    public let configuration: Finalize10BitConfiguration

    private struct FinalizeParamsMetal {
        var width: UInt32
        var height: UInt32
        var frameIndex: UInt32
        var planeSalt: UInt32
        var minVal: UInt32
        var maxVal: UInt32
        var enableDither: UInt32
    }

    public init(context: GPUContext, configuration: Finalize10BitConfiguration = .charlotteDefault) {
        self.context = context
        self.configuration = configuration
    }

    /// Performs `std.MaskedMerge(clipa=debanded, clipb=original, mask=lumaMask16, planes=[0])`.
    ///
    /// Luma blends between `debanded` (`mask == 0`) and `original` (`mask == 65535`);
    /// chroma planes (`U`, `V`) are preserved directly from `debanded`.
    public func maskedMerge(
        debanded: YUV420Frame,
        original: YUV420Frame,
        lumaMask16: Data
    ) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            guard debanded.width == original.width, debanded.height == original.height else {
                throw CharlotteGPUError.invalidFrameDimensions(
                    width: debanded.width,
                    height: debanded.height,
                    reason: "MaskedMerge inputs must share identical dimensions."
                )
            }
            let d16 = debanded.promotedTo16Bit()
            let o16 = original.promotedTo16Bit()
            let expectedYBytes = d16.width * d16.height * 2
            guard lumaMask16.count == expectedYBytes else {
                throw CharlotteGPUError.invalidPlaneSize(plane: "Mask16", expected: expectedYBytes, actual: lumaMask16.count)
            }

            let bufA = try context.makeSharedBuffer(from: d16.yPlane)
            let bufB = try context.makeSharedBuffer(from: o16.yPlane)
            let bufM = try context.makeSharedBuffer(from: lumaMask16)
            let outY = try maskedMergeBuffer(clipA: bufA, clipB: bufB, mask: bufM, pixelCount: d16.width * d16.height)

            return try YUV420Frame(
                width: d16.width,
                height: d16.height,
                format: .yuv420p16,
                colorMetadata: d16.colorMetadata,
                yPlane: Data(bytes: outY.contents(), count: expectedYBytes),
                uPlane: d16.uPlane,
                vPlane: d16.vPlane
            )
        }
    }

    /// Down-quantizes a 16-bit (or promoted) ``YUV420Frame`` to 10-bit `YUV420P10` with `RANDOM` dithering
    /// and optional TV limited-range clamping (`[64, 940]` Y, `[64, 960]` UV).
    public func finalize(frame: YUV420Frame, frameIndex: UInt32 = 0) throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let frame16 = frame.promotedTo16Bit()
            let yIn = try context.makeSharedBuffer(from: frame16.yPlane)
            let uIn = try context.makeSharedBuffer(from: frame16.uPlane)
            let vIn = try context.makeSharedBuffer(from: frame16.vPlane)

            return try finalizeBuffers(
                y16Buf: yIn,
                u16Buf: uIn,
                v16Buf: vIn,
                width: frame16.width,
                height: frame16.height,
                colorMetadata: frame16.colorMetadata,
                frameIndex: frameIndex
            )
        }
    }

    internal func maskedMergeBuffer(
        clipA: any MTLBuffer,
        clipB: any MTLBuffer,
        mask: any MTLBuffer,
        pixelCount: Int
    ) throws -> any MTLBuffer {
        let dst = try context.makeSharedBuffer(length: pixelCount * 2)
        let pipe = try context.computePipeline(library: "Finalize10Bit", function: "masked_merge_u16")
        try context.runCommandBuffer(stage: "Finalize10Bit.maskedMerge") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "Finalize10Bit", reason: "No compute encoder.")
            }
            var countU = UInt32(pixelCount)
            enc.setComputePipelineState(pipe)
            enc.setBuffer(clipA, offset: 0, index: 0)
            enc.setBuffer(clipB, offset: 0, index: 1)
            enc.setBuffer(mask, offset: 0, index: 2)
            enc.setBuffer(dst, offset: 0, index: 3)
            enc.setBytes(&countU, length: 4, index: 4)
            let tgW = min(pipe.maxTotalThreadsPerThreadgroup, max(1, pixelCount))
            enc.dispatchThreads(
                MTLSize(width: pixelCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: 1, depth: 1)
            )
            enc.endEncoding()
        }
        return dst
    }

    internal func finalizeBuffers(
        y16Buf: any MTLBuffer,
        u16Buf: any MTLBuffer,
        v16Buf: any MTLBuffer,
        width: Int,
        height: Int,
        colorMetadata: ColorMetadata,
        frameIndex: UInt32
    ) throws -> YUV420Frame {
        let cw = (width + 1) / 2
        let ch = (height + 1) / 2

        let yOut = try context.makeSharedBuffer(length: width * height * 2)
        let uOut = try context.makeSharedBuffer(length: cw * ch * 2)
        let vOut = try context.makeSharedBuffer(length: cw * ch * 2)

        let pipe = try context.computePipeline(library: "Finalize10Bit", function: "finalize_u16_to_u10")
        let limitTV = configuration.clampToLimitedRange && colorMetadata.range == .limited
        let yMin: UInt32 = limitTV ? 64 : 0
        let yMax: UInt32 = limitTV ? 940 : 1023
        let uvMin: UInt32 = limitTV ? 64 : 0
        let uvMax: UInt32 = limitTV ? 960 : 1023
        let ditherFlag: UInt32 = configuration.enableRandomDither ? 1 : 0

        try context.runCommandBuffer(stage: "Finalize10Bit.quantize") { cmdBuf in
            guard let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw CharlotteGPUError.executionFailed(stage: "Finalize10Bit", reason: "No compute encoder.")
            }
            enc.setComputePipelineState(pipe)

            func encodePlane(
                src: any MTLBuffer,
                dst: any MTLBuffer,
                w: Int,
                h: Int,
                salt: UInt32,
                minV: UInt32,
                maxV: UInt32
            ) {
                var params = FinalizeParamsMetal(
                    width: UInt32(w),
                    height: UInt32(h),
                    frameIndex: frameIndex,
                    planeSalt: salt,
                    minVal: minV,
                    maxVal: maxV,
                    enableDither: ditherFlag
                )
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(dst, offset: 0, index: 1)
                enc.setBytes(&params, length: MemoryLayout<FinalizeParamsMetal>.size, index: 2)
                let tg = GPUContext.threadgroupSize2D(for: pipe, width: w, height: h)
                enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)
            }

            encodePlane(src: y16Buf, dst: yOut, w: width, h: height, salt: 0x9E37_79B9, minV: yMin, maxV: yMax)
            encodePlane(src: u16Buf, dst: uOut, w: cw, h: ch, salt: 0x85EB_CA6B, minV: uvMin, maxV: uvMax)
            encodePlane(src: v16Buf, dst: vOut, w: cw, h: ch, salt: 0xC2B2_AE35, minV: uvMin, maxV: uvMax)
            enc.endEncoding()
        }

        return try YUV420Frame(
            width: width,
            height: height,
            format: .yuv420p10,
            colorMetadata: colorMetadata,
            yPlane: Data(bytes: yOut.contents(), count: width * height * 2),
            uPlane: Data(bytes: uOut.contents(), count: cw * ch * 2),
            vPlane: Data(bytes: vOut.contents(), count: cw * ch * 2)
        )
    }
}
