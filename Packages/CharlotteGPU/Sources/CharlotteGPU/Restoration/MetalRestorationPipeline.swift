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

/// GPU-resident 10-bit (`YUV420P10`, little-endian `UInt16` samples in `0...1023`) plane buffers
/// produced by ``MetalRestorationPipeline/restoreToGPUBuffers(frame:frameIndex:waitUntilCompleted:)`` or
/// ``MetalRestorationPipeline/restoreRawYUV420P8ToGPUBuffers(contiguousData:width:height:colorMetadata:frameIndex:waitUntilCompleted:)``.
///
/// Feed directly into ``ArtCNNUpscaler/upscaleGPUPhase(from:targetHeight:)`` to eliminate CPU↔GPU
/// readback and re-upload round-trips between restoration and super-resolution. Raw `MTLBuffer` handles
/// are kept internal while GPU work may be in flight; external callers read via ``completedBuffers()``,
/// ``toYUV420Frame()``, or ``toContiguousYUV420P10()``, each of which synchronizes first.
public struct RestoredGPUBuffers: @unchecked Sendable {
    internal let y10Buf: any MTLBuffer
    internal let u10Buf: any MTLBuffer
    internal let v10Buf: any MTLBuffer
    public let width: Int
    public let height: Int
    public let chromaWidth: Int
    public let chromaHeight: Int
    public let colorMetadata: ColorMetadata

    internal let commandQueue: any MTLCommandQueue
    internal let pendingCommandBuffer: (any MTLCommandBuffer)?

    /// Expected byte length of the 10-bit luma (`Y`) plane (`width * height * 2`).
    public var lumaByteCount: Int { width * height * 2 }

    /// Expected byte length of each 10-bit chroma (`U` or `V`) plane (`chromaWidth * chromaHeight * 2`).
    public var chromaByteCount: Int { chromaWidth * chromaHeight * 2 }

    /// Expected total contiguous `YUV420P10` byte length (`Y + U + V`).
    public var totalByteCount: Int { lumaByteCount + 2 * chromaByteCount }

    /// Blocks until the underlying restoration command buffer completes (no-op if already completed)
    /// and throws if the GPU reported an execution error.
    public func waitUntilCompleted() throws {
        try autoreleasepool {
            guard let cb = pendingCommandBuffer else { return }
            cb.waitUntilCompleted()
            if let error = cb.error {
                throw CharlotteGPUError.executionFailed(stage: "MetalRestorationPipeline", reason: error.localizedDescription)
            }
            if cb.status == .error {
                throw CharlotteGPUError.executionFailed(
                    stage: "MetalRestorationPipeline",
                    reason: "Command buffer finished with status .error."
                )
            }
        }
    }

    /// Waits for GPU restoration to complete (if still in flight) and returns coherent 10-bit `MTLBuffer` planes.
    public func completedBuffers() throws -> (y10: any MTLBuffer, u10: any MTLBuffer, v10: any MTLBuffer) {
        try waitUntilCompleted()
        return (y10Buf, u10Buf, v10Buf)
    }

    /// Copies the GPU-resident 10-bit planes into a standalone ``YUV420Frame``.
    public func toYUV420Frame() throws -> YUV420Frame {
        try autoreleasepool {
            try waitUntilCompleted()
            return try YUV420Frame(
                width: width,
                height: height,
                format: .yuv420p10,
                colorMetadata: colorMetadata,
                yPlane: Data(bytes: y10Buf.contents(), count: lumaByteCount),
                uPlane: Data(bytes: u10Buf.contents(), count: chromaByteCount),
                vPlane: Data(bytes: v10Buf.contents(), count: chromaByteCount)
            )
        }
    }

    /// Packs the GPU-resident 10-bit planes directly into a single contiguous `YUV420P10` (`Y || U || V`) `Data`
    /// with one allocation and three `memcpy`s (zero intermediate per-plane `Data` allocations).
    public func toContiguousYUV420P10() throws -> Data {
        try autoreleasepool {
            try waitUntilCompleted()
            let yBytes = lumaByteCount
            let uvBytes = chromaByteCount
            var data = Data(count: yBytes + 2 * uvBytes)
            data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(base, y10Buf.contents(), yBytes)
                memcpy(base.advanced(by: yBytes), u10Buf.contents(), uvBytes)
                memcpy(base.advanced(by: yBytes + uvBytes), v10Buf.contents(), uvBytes)
            }
            return data
        }
    }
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

    /// Runs the full restoration DAG inside a **single `MTLCommandBuffer`** and returns GPU-resident 10-bit
    /// `MTLBuffer` planes (`y10Buf`, `u10Buf`, `v10Buf`).
    ///
    /// Pass `waitUntilCompleted: false` when immediately chaining into ``ArtCNNUpscaler/upscaleGPUPhase(from:targetHeight:)``
    /// on the same ``GPUContext`` to eliminate the inter-stage CPU synchronization bubble.
    public func restoreToGPUBuffers(
        frame: YUV420Frame,
        frameIndex: UInt32 = 0,
        waitUntilCompleted: Bool = true
    ) throws -> RestoredGPUBuffers {
        try autoreleasepool {
            try Task.checkCancellation()
            let w = frame.width
            let h = frame.height
            let cw = frame.chromaWidth
            let ch = frame.chromaHeight

            let rawY = try context.makeSharedBuffer(from: frame.yPlane)
            let rawU = try context.makeSharedBuffer(from: frame.uPlane)
            let rawV = try context.makeSharedBuffer(from: frame.vPlane)

            return try encodeFullRestorationCommandBuffer(
                width: w,
                height: h,
                chromaWidth: cw,
                chromaHeight: ch,
                sourceFormat: frame.format,
                colorMetadata: frame.colorMetadata,
                frameIndex: frameIndex,
                waitUntilCompleted: waitUntilCompleted,
                srcYRaw: rawY, yElemOffset: 0,
                srcURaw: rawU, uElemOffset: 0,
                srcVRaw: rawV, vElemOffset: 0
            )
        }
    }

    /// Runs the full restoration DAG directly on a raw contiguous 8-bit `YUV420P8` (`Y || U || V`) buffer
    /// inside a **single `MTLCommandBuffer`** without constructing intermediate per-plane `Data` copies.
    ///
    /// Pass `waitUntilCompleted: false` when immediately chaining into ``ArtCNNUpscaler/upscaleGPUPhase(from:targetHeight:)``
    /// on the same ``GPUContext`` to eliminate the inter-stage CPU synchronization bubble.
    public func restoreRawYUV420P8ToGPUBuffers(
        contiguousData: Data,
        width: Int,
        height: Int,
        colorMetadata: ColorMetadata = .genshinDefault,
        frameIndex: UInt32 = 0,
        waitUntilCompleted: Bool = true
    ) throws -> RestoredGPUBuffers {
        try autoreleasepool {
            try Task.checkCancellation()
            let counts = try YUV420Frame.checkedPlaneByteCounts(width: width, height: height, format: .yuv420p8)
            guard contiguousData.count == counts.totalBytes else {
                throw CharlotteGPUError.invalidPlaneSize(
                    plane: "YUV420",
                    expected: counts.totalBytes,
                    actual: contiguousData.count
                )
            }
            let cw = (width + 1) / 2
            let ch = (height + 1) / 2
            let rawContiguousBuf = try context.makeSharedBuffer(from: contiguousData)

            return try encodeFullRestorationCommandBuffer(
                width: width,
                height: height,
                chromaWidth: cw,
                chromaHeight: ch,
                sourceFormat: .yuv420p8,
                colorMetadata: colorMetadata,
                frameIndex: frameIndex,
                waitUntilCompleted: waitUntilCompleted,
                srcYRaw: rawContiguousBuf, yElemOffset: 0,
                srcURaw: rawContiguousBuf, uElemOffset: counts.yBytes,
                srcVRaw: rawContiguousBuf, vElemOffset: counts.yBytes + counts.uvBytes
            )
        }
    }

    /// Runs the full restoration chain on `frame`, returning a 10-bit `YUV420P10` frame.
    public func restore(frame: YUV420Frame, frameIndex: UInt32 = 0) async throws -> YUV420Frame {
        try autoreleasepool {
            let gpuBuffers = try restoreToGPUBuffers(frame: frame, frameIndex: frameIndex, waitUntilCompleted: true)
            return try gpuBuffers.toYUV420Frame()
        }
    }

    private func encodeFullRestorationCommandBuffer(
        width w: Int,
        height h: Int,
        chromaWidth cw: Int,
        chromaHeight ch: Int,
        sourceFormat: YUVPixelFormat,
        colorMetadata: ColorMetadata,
        frameIndex: UInt32,
        waitUntilCompleted: Bool,
        srcYRaw: any MTLBuffer,
        yElemOffset: Int,
        srcURaw: any MTLBuffer,
        uElemOffset: Int,
        srcVRaw: any MTLBuffer,
        vElemOffset: Int
    ) throws -> RestoredGPUBuffers {
        let yCount = w * h
        let uvCount = cw * ch
        let y16Bytes = yCount * 2
        let uv16Bytes = uvCount * 2

        let y10Out = try context.makeSharedBuffer(length: y16Bytes)
        let u10Out = try context.makeSharedBuffer(length: uv16Bytes)
        let v10Out = try context.makeSharedBuffer(length: uv16Bytes)

        let srcY16: any MTLBuffer
        let srcU16: any MTLBuffer
        let srcV16: any MTLBuffer
        let needsPromote = (sourceFormat != .yuv420p16 || yElemOffset != 0 || uElemOffset != 0 || vElemOffset != 0)
        if needsPromote {
            srcY16 = try context.makePrivateBuffer(length: y16Bytes)
            srcU16 = try context.makePrivateBuffer(length: uv16Bytes)
            srcV16 = try context.makePrivateBuffer(length: uv16Bytes)
        } else {
            srcY16 = srcYRaw
            srcU16 = srcURaw
            srcV16 = srcVRaw
        }

        guard let cmdBuf = context.commandQueue.makeCommandBuffer() else {
            throw CharlotteGPUError.executionFailed(
                stage: "MetalRestorationPipeline",
                reason: "Failed to create MTLCommandBuffer."
            )
        }

        // Compute Encoder 1: GPU promote16(Y, U, V) -> DeblockQED(Y, U, V) -> DetailMask(Y)
        guard let enc1 = cmdBuf.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "MetalRestorationPipeline", reason: "No compute encoder.")
        }
        if needsPromote {
            try context.encodePromotePlaneTo16Bit(
                encoder: enc1, srcBuf: srcYRaw, srcElementOffset: yElemOffset, dstBuf: srcY16,
                count: yCount, format: sourceFormat, range: colorMetadata.range, isChroma: false
            )
            try context.encodePromotePlaneTo16Bit(
                encoder: enc1, srcBuf: srcURaw, srcElementOffset: uElemOffset, dstBuf: srcU16,
                count: uvCount, format: sourceFormat, range: colorMetadata.range, isChroma: true
            )
            try context.encodePromotePlaneTo16Bit(
                encoder: enc1, srcBuf: srcVRaw, srcElementOffset: vElemOffset, dstBuf: srcV16,
                count: uvCount, format: sourceFormat, range: colorMetadata.range, isChroma: true
            )
            enc1.memoryBarrier(scope: .buffers)
        }

        let (debY, debU, debV) = try deblockStage.encodePlanes16(
            into: enc1,
            origY: srcY16,
            origU: srcU16,
            origV: srcV16,
            width: w,
            height: h,
            chromaWidth: cw,
            chromaHeight: ch
        )

        let maskBuf = try detailMaskStage.encodeComputeMask(
            into: enc1,
            luma16Buf: debY,
            width: w,
            height: h
        )
        enc1.endEncoding()

        // Blit + Compute + Blit: Dual-pass PlaceboDeband on deblocked Y, U, V (hardware r16Unorm bilinear)
        let (dbdY, dbdU, dbdV) = try debandStage.encodePlanes16(
            into: cmdBuf,
            srcY: debY,
            srcU: debU,
            srcV: debV,
            width: w,
            height: h,
            chromaWidth: cw,
            chromaHeight: ch,
            frameIndex: frameIndex
        )

        // Compute Encoder 2: MaskedMerge(Y) -> Finalize10Bit(Y, U, V)
        guard let enc2 = cmdBuf.makeComputeCommandEncoder() else {
            throw CharlotteGPUError.executionFailed(stage: "MetalRestorationPipeline", reason: "No compute encoder.")
        }
        let mergedY = try finalizeStage.encodeMaskedMerge(
            into: enc2,
            clipA: dbdY,
            clipB: srcY16,
            mask: maskBuf,
            pixelCount: yCount
        )
        try finalizeStage.encodeFinalize(
            into: enc2,
            y16Buf: mergedY,
            u16Buf: dbdU,
            v16Buf: dbdV,
            y10Out: y10Out,
            u10Out: u10Out,
            v10Out: v10Out,
            width: w,
            height: h,
            colorMetadata: colorMetadata,
            frameIndex: frameIndex
        )
        enc2.endEncoding()

        cmdBuf.commit()

        let buffers = RestoredGPUBuffers(
            y10Buf: y10Out,
            u10Buf: u10Out,
            v10Buf: v10Out,
            width: w,
            height: h,
            chromaWidth: cw,
            chromaHeight: ch,
            colorMetadata: colorMetadata,
            commandQueue: context.commandQueue,
            pendingCommandBuffer: waitUntilCompleted ? nil : cmdBuf
        )

        if waitUntilCompleted {
            cmdBuf.waitUntilCompleted()
            if let error = cmdBuf.error {
                throw CharlotteGPUError.executionFailed(
                    stage: "MetalRestorationPipeline",
                    reason: error.localizedDescription
                )
            }
            if cmdBuf.status == .error {
                throw CharlotteGPUError.executionFailed(
                    stage: "MetalRestorationPipeline",
                    reason: "Command buffer finished with status .error."
                )
            }
            try Task.checkCancellation()
        }

        return buffers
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
