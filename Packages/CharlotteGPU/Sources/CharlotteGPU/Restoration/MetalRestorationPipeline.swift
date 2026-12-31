// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Metal

/// Full configuration for ``MetalRestorationPipeline`` (`vs/default.py` native Metal port).
public struct RestorationConfiguration: Sendable, Equatable {
    public var deblock: DeblockQEDConfiguration
    public var detailMask: DetailMaskConfiguration
    public var deband: PlaceboDebandConfiguration
    public var finalize: Finalize10BitConfiguration

    public init(
        deblock: DeblockQEDConfiguration = .charlotteDefault,
        detailMask: DetailMaskConfiguration = .charlotteDefault,
        deband: PlaceboDebandConfiguration = .charlotteDefault,
        finalize: Finalize10BitConfiguration = .charlotteDefault
    ) {
        self.deblock = deblock
        self.detailMask = detailMask
        self.deband = deband
        self.finalize = finalize
    }

    /// Upstream `vs/default.py` default restoration chain.
    public static let charlotteDefault = RestorationConfiguration()
}

/// Intermediate and final outputs from ``MetalRestorationPipeline/restoreWithIntermediates(frame:frameIndex:)``
/// for stage-by-stage Golden-Frame verification and diagnostics.
public struct RestorationIntermediates: Sendable, Equatable {
    public let source16: YUV420Frame
    public let deblocked16: YUV420Frame
    public let detailMask16: Data
    public let debanded16: YUV420Frame
    public let merged16: YUV420Frame
    public let final10: YUV420Frame
}

/// Native Apple Silicon Metal compute port of upstream Charlotte's `vs/default.py` restoration chain:
/// `initialize_clip(16-bit)` -> `deblock_qed(24, 0)` -> `deband_detail_mask` -> dual-pass `placebo_deband`
/// -> luma `MaskedMerge` -> 10-bit `RANDOM` dither & TV limited-range finalize.
public final class MetalRestorationPipeline: Sendable {
    public let context: GPUContext
    public let configuration: RestorationConfiguration

    public let deblockStage: DeblockQEDStage
    public let detailMaskStage: DetailMaskStage
    public let debandStage: PlaceboDebandStage
    public let finalizeStage: Finalize10BitStage

    public init(
        context: GPUContext,
        configuration: RestorationConfiguration = .charlotteDefault
    ) {
        self.context = context
        self.configuration = configuration
        self.deblockStage = DeblockQEDStage(context: context, configuration: configuration.deblock)
        self.detailMaskStage = DetailMaskStage(context: context, configuration: configuration.detailMask)
        self.debandStage = PlaceboDebandStage(context: context, configuration: configuration.deband)
        self.finalizeStage = Finalize10BitStage(context: context, configuration: configuration.finalize)
    }

    /// Runs the full restoration chain on `frame`, returning a 10-bit `YUV420P10` frame.
    public func restore(frame: YUV420Frame, frameIndex: UInt32 = 0) async throws -> YUV420Frame {
        try autoreleasepool {
            try Task.checkCancellation()
            let frame16 = frame.promotedTo16Bit()
            let w = frame16.width
            let h = frame16.height
            let cw = frame16.chromaWidth
            let ch = frame16.chromaHeight

            let srcY = try context.makeSharedBuffer(from: frame16.yPlane)
            let srcU = try context.makeSharedBuffer(from: frame16.uPlane)
            let srcV = try context.makeSharedBuffer(from: frame16.vPlane)

            // 1. DeblockQED on Y, U, V
            let debY = try deblockStage.processPlaneBuffer16(origBuf: srcY, width: w, height: h, isChroma: false)
            let debU = try deblockStage.processPlaneBuffer16(origBuf: srcU, width: cw, height: ch, isChroma: true)
            let debV = try deblockStage.processPlaneBuffer16(origBuf: srcV, width: cw, height: ch, isChroma: true)
            try Task.checkCancellation()

            // 2. DetailMask computed on deblocked luma
            let maskBuf = try detailMaskStage.computeMaskBuffer(luma16Buf: debY, width: w, height: h)
            try Task.checkCancellation()

            // 3. Dual-pass PlaceboDeband on deblocked Y, U, V (matching vs-placebo's per-plane PRNG seed stride of 3)
            let baseSeed = frameIndex &* 3
            let dbdY = try debandStage.processPlaneBuffer16(srcBuf: debY, width: w, height: h, seed: baseSeed)
            let dbdU = try debandStage.processPlaneBuffer16(srcBuf: debU, width: cw, height: ch, seed: baseSeed &+ 1)
            let dbdV = try debandStage.processPlaneBuffer16(srcBuf: debV, width: cw, height: ch, seed: baseSeed &+ 2)
            try Task.checkCancellation()

            // 4. MaskedMerge on luma only (`clipa=deband`, `clipb=clip`, `mask=detailMask`, `planes=[0]`)
            let mergedY = try finalizeStage.maskedMergeBuffer(
                clipA: dbdY,
                clipB: srcY,
                mask: maskBuf,
                pixelCount: w * h
            )
            try Task.checkCancellation()

            // 5. Finalize 16-bit -> 10-bit with RANDOM dither and optional TV limited-range clamp
            return try finalizeStage.finalizeBuffers(
                y16Buf: mergedY,
                u16Buf: dbdU,
                v16Buf: dbdV,
                width: w,
                height: h,
                colorMetadata: frame16.colorMetadata,
                frameIndex: frameIndex
            )
        }
    }

    /// Runs the full restoration chain and returns every intermediate stage for inspection or parity testing.
    public func restoreWithIntermediates(
        frame: YUV420Frame,
        frameIndex: UInt32 = 0
    ) async throws -> RestorationIntermediates {
        try autoreleasepool {
            try Task.checkCancellation()
            let source16 = frame.promotedTo16Bit()
            let deblocked16 = try deblockStage.process(frame: source16)
            try Task.checkCancellation()
            let detailMask16 = try detailMaskStage.computeMask(
                luma16: deblocked16.yPlane,
                width: deblocked16.width,
                height: deblocked16.height
            )
            try Task.checkCancellation()
            let debanded16 = try debandStage.process(frame: deblocked16, frameIndex: frameIndex)
            try Task.checkCancellation()
            let merged16 = try finalizeStage.maskedMerge(
                debanded: debanded16,
                original: source16,
                lumaMask16: detailMask16
            )
            try Task.checkCancellation()
            let final10 = try finalizeStage.finalize(frame: merged16, frameIndex: frameIndex)

            return RestorationIntermediates(
                source16: source16,
                deblocked16: deblocked16,
                detailMask16: detailMask16,
                debanded16: debanded16,
                merged16: merged16,
                final10: final10
            )
        }
    }
}
