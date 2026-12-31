// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import CharlotteMedia
import CharlotteResources
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// Native macOS 27 Apple Silicon hardware HEVC Main10 encoder powered by `VTCompressionSession`
/// (sanitized uncapped `kVTCompressionPreset_ConsistentQuality` +
/// `kVTCompressionPropertyKey_ConstantQualityFactor`), pass-through `AVAssetWriter` (`.mov`),
/// and zero-reencode FFmpeg Matroska remuxing.
public struct VideoToolboxEncoder: Sendable {
    /// Default bounded input frame queue depth decoupling frame production from VideoToolbox submission.
    public static let defaultFrameQueueCapacity: Int = 4

    /// Default bounded output queue depth for compressed HEVC `CMSampleBuffer`s between VT and `AVAssetWriter`.
    private static let encodedSampleQueueCapacity: Int = 32

    /// Default look-ahead frame window applied when no preset configures
    /// `kVTCompressionPropertyKey_SuggestedLookAheadFrameCount`.
    private static let defaultLookAheadFrameCount: Int = 8

    /// Bitrate- and VBV-capping keys stripped from `kVTCompressionPreset_ConsistentQuality` so
    /// high-resolution archival encodes scale freely with `ConstantQualityFactor` instead of
    /// saturating a streaming bitrate ceiling.
    internal static let bitrateCappingPresetKeys: Set<String> = [
        kVTCompressionPropertyKey_VBVMaxBitRate as String,
        kVTCompressionPropertyKey_VBVBufferDuration as String,
        kVTCompressionPropertyKey_VBVInitialDelayPercentage as String,
        kVTCompressionPropertyKey_AverageBitRate as String,
        kVTCompressionPropertyKey_DataRateLimits as String,
        kVTCompressionPropertyKey_VariableBitRate as String,
        kVTCompressionPropertyKey_ConstantBitRate as String,
    ]

    public let ffmpegRunner: FFmpegRunner

    public init(ffmpegRunner: FFmpegRunner) {
        self.ffmpegRunner = ffmpegRunner
    }

    /// Maps an `x265` CRF value (`0...51`, lower = higher quality) smoothly and monotonically onto
    /// macOS 27 `kVTCompressionPropertyKey_ConstantQualityFactor` (`[0.15, 0.95]`, higher = higher quality).
    ///
    /// Calibrated with VBV bitrate caps stripped from `kVTCompressionPreset_ConsistentQuality` so
    /// Charlotte's default `CRF 13.0` maps to `0.85` (tracking `libx265 slow` visual fidelity on
    /// high-bitrate 4K 10-bit video while scaling monotonically from `CRF 0 -> 0.95` to `CRF 51 -> 0.15`).
    public static func constantQualityFactor(forCRF crf: Double) -> Float {
        let clampedCRF = min(max(crf.isFinite ? crf : RunOptions.defaultCRF, RunOptions.minCRF), RunOptions.maxCRF)
        let quality: Double
        if clampedCRF <= RunOptions.defaultCRF {
            let t = clampedCRF / RunOptions.defaultCRF
            quality = 0.95 - t * (0.95 - 0.85)
        } else {
            let t = (clampedCRF - RunOptions.defaultCRF) / (RunOptions.maxCRF - RunOptions.defaultCRF)
            quality = 0.85 - t * (0.85 - 0.15)
        }
        return Float(min(max(quality, 0.15), 0.95))
    }

    /// Returns a sanitized copy of a `kVTCompressionPreset_ConsistentQuality` dictionary with all
    /// bitrate- and VBV-capping keys removed while preserving non-capping quality keys such as
    /// `kVTCompressionPropertyKey_SuggestedLookAheadFrameCount`.
    internal static func sanitizedConsistentQualityPreset(_ rawPreset: NSDictionary) -> [String: Any] {
        var sanitized: [String: Any] = [:]
        sanitized.reserveCapacity(rawPreset.count)
        for (rawKey, value) in rawPreset {
            guard let key = rawKey as? String else { continue }
            if bitrateCappingPresetKeys.contains(key) {
                continue
            }
            sanitized[key] = value
        }
        return sanitized
    }

    /// Encodes frames from `processor` using native macOS 27 `VTCompressionSession` Main10 into a
    /// temporary `.mov` file, then stream-copy remuxes video + audio + subtitles + font attachments
    /// into `partialOutputURL` (`.mkv.part`) using the bundled `ffmpeg`.
    public func encodeWithProcessor(
        request: VideoProcessingRequest,
        processor: any VideoFrameProcessing,
        crf: Double,
        partialOutputURL: URL,
        audioURLs: [URL],
        subtitleURLs: [URL],
        fontURLs: [URL],
        defaultAudio: AudioLanguage,
        defaultSubtitle: SubtitleLanguage,
        supportsTimestampScale: Bool,
        ffmpegURL: URL? = nil,
        frameQueueCapacity: Int = VideoToolboxEncoder.defaultFrameQueueCapacity,
        onStageStart: (@Sendable (_ totalFrames: Int64) -> Void)? = nil,
        onProgress: (@Sendable (_ currentFrame: Int64, _ totalFrames: Int64) -> Void)? = nil,
        onLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let resolvedFFmpeg = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()

        let parentDir = partialOutputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stem = partialOutputURL.deletingPathExtension().lastPathComponent
        let tempMovURL = parentDir.appendingPathComponent(
            ".\(stem)_vt_\(UUID().uuidString.prefix(8)).mov",
            isDirectory: false
        )
        defer {
            try? FileManager.default.removeItem(at: tempMovURL)
        }

        try await encodeToMOV(
            request: request,
            processor: processor,
            crf: crf,
            outputMOVURL: tempMovURL,
            ffmpegURL: resolvedFFmpeg,
            frameQueueCapacity: frameQueueCapacity,
            onStageStart: onStageStart,
            onProgress: onProgress,
            onLog: onLog
        )

        try Task.checkCancellation()

        let muxArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: partialOutputURL,
            codecArgs: ["-c", "copy"],
            audioURLs: audioURLs,
            subtitleURLs: subtitleURLs,
            fontURLs: fontURLs,
            defaultAudio: defaultAudio,
            defaultSubtitle: defaultSubtitle,
            supportsTimestampScale: supportsTimestampScale
        )
        try await ffmpegRunner.runFFmpeg(
            arguments: ["-i", tempMovURL.path] + muxArgs,
            errorContext: "VideoToolbox Matroska remux failed",
            ffmpegURL: resolvedFFmpeg
        )
    }

    /// Encodes frames from `processor` directly into a QuickTime `.mov` file using native macOS 27
    /// `VTCompressionSession` HEVC Main10 and pass-through `AVAssetWriter`.
    public func encodeToMOV(
        request: VideoProcessingRequest,
        processor: any VideoFrameProcessing,
        crf: Double,
        outputMOVURL: URL,
        ffmpegURL: URL? = nil,
        frameQueueCapacity: Int = VideoToolboxEncoder.defaultFrameQueueCapacity,
        onStageStart: (@Sendable (_ totalFrames: Int64) -> Void)? = nil,
        onProgress: (@Sendable (_ currentFrame: Int64, _ totalFrames: Int64) -> Void)? = nil,
        onLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let resolvedFFmpeg = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        let qualityFactor = Self.constantQualityFactor(forCRF: crf)

        let inputChannel = BoundedAsyncChannel<InputItem>(capacity: max(1, frameQueueCapacity))
        let encodedChannel = BoundedAsyncChannel<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>(
            capacity: Self.encodedSampleQueueCapacity
        )
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let totalFramesBox = OSAllocatedUnfairLock<Int64>(initialState: 0)

        let writerTask = Task<Int64, any Error>(priority: .userInitiated) {
            try await Self.runAssetWriterDrainer(
                encodedChannel: encodedChannel,
                inputChannel: inputChannel,
                outputMOVURL: outputMOVURL,
                cancelFlag: cancelFlag,
                totalFramesBox: totalFramesBox,
                onProgress: onProgress
            )
        }

        let feedTask = Task<Result<Int64, any Error>, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Int64, any Error>, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Self.runEncodeWorker(
                        inputChannel: inputChannel,
                        encodedChannel: encodedChannel,
                        qualityFactor: qualityFactor,
                        cancelFlag: cancelFlag,
                        onLog: onLog
                    )
                    continuation.resume(returning: result)
                }
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await processor.processVideo(
                    request: request,
                    ffmpegURL: resolvedFFmpeg,
                    onHeader: { info in
                        totalFramesBox.withLock { $0 = Int64(info.frameCount) }
                        onStageStart?(Int64(info.frameCount))
                        try await inputChannel.send(.header(info))
                    },
                    onFrame: { frameIndex, planarYUV in
                        try Task.checkCancellation()
                        try await inputChannel.send(.frame(index: frameIndex, planarYUV: planarYUV))
                    }
                )
                inputChannel.finish()
            } onCancel: {
                cancelFlag.withLock { $0 = true }
                inputChannel.cancel()
                encodedChannel.cancel()
                writerTask.cancel()
            }
        } catch {
            if Task.isCancelled || error is CancellationError {
                cancelFlag.withLock { $0 = true }
                inputChannel.cancel()
                encodedChannel.cancel()
                writerTask.cancel()
                _ = await feedTask.value
                _ = try? await writerTask.value
                try? FileManager.default.removeItem(at: outputMOVURL)
                throw CancellationError()
            }
            inputChannel.fail(error)
            encodedChannel.fail(error)
            let workerResult = await feedTask.value
            _ = try? await writerTask.value
            try? FileManager.default.removeItem(at: outputMOVURL)
            // If the encoder worker recorded a more specific VideoToolbox error that caused
            // the producer's channel send to abort, prefer the worker's root cause.
            if case .failure(let workerError) = workerResult,
               workerError is EngineError,
               !(error is EngineError) {
                throw workerError
            }
            throw error
        }

        let feedResult = await withTaskCancellationHandler {
            await feedTask.value
        } onCancel: {
            cancelFlag.withLock { $0 = true }
            inputChannel.cancel()
            encodedChannel.cancel()
            writerTask.cancel()
        }

        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
            writerTask.cancel()
            _ = try? await writerTask.value
            try? FileManager.default.removeItem(at: outputMOVURL)
            throw CancellationError()
        }

        let submittedFrames: Int64
        switch feedResult {
        case .success(let count):
            submittedFrames = count
        case .failure(let feedError):
            encodedChannel.fail(feedError)
            _ = try? await writerTask.value
            try? FileManager.default.removeItem(at: outputMOVURL)
            throw feedError
        }

        let writtenFrames: Int64
        do {
            writtenFrames = try await withTaskCancellationHandler {
                try await writerTask.value
            } onCancel: {
                cancelFlag.withLock { $0 = true }
                encodedChannel.cancel()
                writerTask.cancel()
            }
        } catch {
            try? FileManager.default.removeItem(at: outputMOVURL)
            if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                throw CancellationError()
            }
            throw error
        }

        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
            try? FileManager.default.removeItem(at: outputMOVURL)
            throw CancellationError()
        }

        guard writtenFrames == submittedFrames, writtenFrames > 0 else {
            try? FileManager.default.removeItem(at: outputMOVURL)
            throw EngineError.videoToolboxFailed(
                "Encoded frame count mismatch: wrote \(writtenFrames) of \(submittedFrames) submitted frames."
            )
        }
    }

    // MARK: - Planar YUV -> Pooled CVPixelBuffer (P010 / 'x420') Conversion

    /// Copies planar `yuv420p10le` (10-bit in LSBs `0...1023`) or `yuv420p8` frame bytes into a
    /// locked Apple `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`'x420'`) pixel buffer
    /// (10-bit in MSBs `sample << 6`, plane 0 = Y, plane 1 = interleaved CbCr) respecting row strides.
    internal static func populateP010PixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        from planarYUV: Data,
        width: Int,
        height: Int,
        pixelFormat: VideoPixelFormat
    ) throws {
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        let expectedBytes: Int
        switch pixelFormat {
        case .yuv420p10le:
            expectedBytes = (width * height + 2 * chromaWidth * chromaHeight) * 2
        case .yuv420p8:
            expectedBytes = width * height + 2 * chromaWidth * chromaHeight
        }
        guard planarYUV.count >= expectedBytes else {
            throw EngineError.videoToolboxFailed(
                "Planar frame size mismatch: got \(planarYUV.count) bytes, expected at least \(expectedBytes) for \(width)x\(height) \(pixelFormat.rawValue)."
            )
        }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, [])
        guard lockStatus == kCVReturnSuccess else {
            throw EngineError.videoToolboxFailed("CVPixelBufferLockBaseAddress failed with status \(lockStatus).")
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let yBaseRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBaseRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            throw EngineError.videoToolboxFailed("CVPixelBuffer is missing Y or CbCr plane base address.")
        }

        let yStrideBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStrideBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let pbPlane0Height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let pbPlane1Height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        guard yStrideBytes >= width * 2,
              yStrideBytes % 2 == 0,
              uvStrideBytes >= chromaWidth * 4,
              uvStrideBytes % 2 == 0,
              pbPlane0Height >= height,
              pbPlane1Height >= chromaHeight else {
            throw EngineError.videoToolboxFailed(
                "CVPixelBuffer plane geometry insufficient for \(width)x\(height) P010."
            )
        }

        let yStrideU16 = yStrideBytes / 2
        let uvStrideU16 = uvStrideBytes / 2
        let yDst = yBaseRaw.assumingMemoryBound(to: UInt16.self)
        let uvDst = uvBaseRaw.assumingMemoryBound(to: UInt16.self)

        planarYUV.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }

            switch pixelFormat {
            case .yuv420p10le:
                let yCount = width * height
                let uvCount = chromaWidth * chromaHeight
                let isAligned = (Int(bitPattern: base) & 1) == 0

                if isAligned {
                    let srcU16 = base.assumingMemoryBound(to: UInt16.self)
                    let uSrcBase = srcU16.advanced(by: yCount)
                    let vSrcBase = uSrcBase.advanced(by: uvCount)

                    let max10 = SIMD8<UInt16>(repeating: 1023)
                    let shift6 = SIMD8<UInt16>(repeating: 6)

                    // Plane 0: Y (MSB 10-bit = sample << 6)
                    for row in 0..<height {
                        let sRow = srcU16.advanced(by: row * width)
                        let dRow = yDst.advanced(by: row * yStrideU16)
                        var x = 0
                        if (Int(bitPattern: sRow) & 15) == 0, (Int(bitPattern: dRow) & 15) == 0 {
                            let sVec = UnsafeRawPointer(sRow).assumingMemoryBound(to: SIMD8<UInt16>.self)
                            let dVec = UnsafeMutableRawPointer(dRow).assumingMemoryBound(to: SIMD8<UInt16>.self)
                            let vecCount = width / 8
                            for vIdx in 0..<vecCount {
                                dVec[vIdx] = pointwiseMin(sVec[vIdx], max10) &<< shift6
                            }
                            x = vecCount * 8
                        }
                        while x < width {
                            let s = sRow[x]
                            dRow[x] = (s > 1023 ? 1023 : s) &<< 6
                            x += 1
                        }
                    }

                    // Plane 1: Interleaved CbCr (even = U << 6, odd = V << 6)
                    for row in 0..<chromaHeight {
                        let uRow = uSrcBase.advanced(by: row * chromaWidth)
                        let vRow = vSrcBase.advanced(by: row * chromaWidth)
                        let dRow = uvDst.advanced(by: row * uvStrideU16)
                        for x in 0..<chromaWidth {
                            let u = uRow[x]
                            let v = vRow[x]
                            dRow[2 * x] = (u > 1023 ? 1023 : u) &<< 6
                            dRow[2 * x + 1] = (v > 1023 ? 1023 : v) &<< 6
                        }
                    }
                } else {
                    // Unaligned fallback for arbitrary Data slices.
                    let uByteOffset = yCount * 2
                    let vByteOffset = (yCount + uvCount) * 2
                    for row in 0..<height {
                        let dRow = yDst.advanced(by: row * yStrideU16)
                        let rowByteOffset = row * width * 2
                        for x in 0..<width {
                            let s = UInt16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: rowByteOffset + x * 2, as: UInt16.self))
                            dRow[x] = (s > 1023 ? 1023 : s) &<< 6
                        }
                    }
                    for row in 0..<chromaHeight {
                        let dRow = uvDst.advanced(by: row * uvStrideU16)
                        let rowByteOffset = row * chromaWidth * 2
                        for x in 0..<chromaWidth {
                            let u = UInt16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: uByteOffset + rowByteOffset + x * 2, as: UInt16.self))
                            let v = UInt16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: vByteOffset + rowByteOffset + x * 2, as: UInt16.self))
                            dRow[2 * x] = (u > 1023 ? 1023 : u) &<< 6
                            dRow[2 * x + 1] = (v > 1023 ? 1023 : v) &<< 6
                        }
                    }
                }

            case .yuv420p8:
                let srcU8 = base.assumingMemoryBound(to: UInt8.self)
                let yCount = width * height
                let uvCount = chromaWidth * chromaHeight
                let uSrcBase = srcU8.advanced(by: yCount)
                let vSrcBase = uSrcBase.advanced(by: uvCount)

                for row in 0..<height {
                    let sRow = srcU8.advanced(by: row * width)
                    let dRow = yDst.advanced(by: row * yStrideU16)
                    for x in 0..<width {
                        dRow[x] = UInt16(sRow[x]) &<< 8
                    }
                }
                for row in 0..<chromaHeight {
                    let uRow = uSrcBase.advanced(by: row * chromaWidth)
                    let vRow = vSrcBase.advanced(by: row * chromaWidth)
                    let dRow = uvDst.advanced(by: row * uvStrideU16)
                    for x in 0..<chromaWidth {
                        dRow[2 * x] = UInt16(uRow[x]) &<< 8
                        dRow[2 * x + 1] = UInt16(vRow[x]) &<< 8
                    }
                }
            }
        }
    }

    // MARK: - Private Worker Pipeline

    private enum InputItem: Sendable {
        case header(VideoStreamInfo)
        case frame(index: Int, planarYUV: Data)
    }

    private static func makeColorAttachments() -> CFDictionary {
        [
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
        ] as CFDictionary
    }

    private static func runEncodeWorker(
        inputChannel: BoundedAsyncChannel<InputItem>,
        encodedChannel: BoundedAsyncChannel<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>,
        qualityFactor: Float,
        cancelFlag: OSAllocatedUnfairLock<Bool>,
        onLog: (@Sendable (LogLevel, String) -> Void)?
    ) -> Result<Int64, any Error> {
        let streamInfo: VideoStreamInfo
        do {
            guard let firstItem = try inputChannel.receiveBlocking() else {
                encodedChannel.finish()
                return .failure(EngineError.videoToolboxFailed("Video processor closed before emitting stream header."))
            }
            guard case .header(let info) = firstItem else {
                encodedChannel.finish()
                return .failure(EngineError.videoToolboxFailed("Video processor emitted frame data before stream header."))
            }
            streamInfo = info
        } catch {
            encodedChannel.fail(error)
            return .failure(error)
        }

        let width = streamInfo.width
        let height = streamInfo.height
        guard width >= 16, height >= 16, width % 2 == 0, height % 2 == 0 else {
            let err = EngineError.videoToolboxFailed(
                "Invalid video dimensions \(width)x\(height) for HEVC Main10 (must be even and >= 16)."
            )
            inputChannel.fail(err)
            encodedChannel.fail(err)
            return .failure(err)
        }

        let session: VTCompressionSession
        do {
            session = try createCompressionSession(
                width: width,
                height: height,
                fpsNumerator: streamInfo.fpsNumerator,
                fpsDenominator: streamInfo.fpsDenominator,
                qualityFactor: qualityFactor,
                onLog: onLog
            )
        } catch {
            inputChannel.fail(error)
            encodedChannel.fail(error)
            return .failure(error)
        }
        defer {
            VTCompressionSessionInvalidate(session)
        }

        let pixelBufferPool: CVPixelBufferPool
        if let sessionPool = VTCompressionSessionGetPixelBufferPool(session) {
            pixelBufferPool = sessionPool
        } else {
            do {
                pixelBufferPool = try createFallbackPixelBufferPool(width: width, height: height)
            } catch {
                inputChannel.fail(error)
                encodedChannel.fail(error)
                return .failure(error)
            }
        }

        // Derive overflow-safe high-precision integer CMTime scale without rounding drift.
        let timescale: CMTimeScale
        let frameStep: Int64
        do {
            let timing = try makeFrameTiming(
                fpsNumerator: streamInfo.fpsNumerator,
                fpsDenominator: streamInfo.fpsDenominator
            )
            timescale = timing.timescale
            frameStep = timing.frameStep
        } catch {
            inputChannel.fail(error)
            encodedChannel.fail(error)
            return .failure(error)
        }
        let frameDuration = CMTime(value: frameStep, timescale: timescale)

        let vtCallbackError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        let cfAttachments = makeColorAttachments()
        var submittedFrames: Int64 = 0

        do {
            while let item = try inputChannel.receiveBlocking() {
                if cancelFlag.withLock({ $0 }) {
                    throw CancellationError()
                }
                if let asyncErr = vtCallbackError.withLock({ $0 }) {
                    throw asyncErr
                }

                guard case .frame(_, let planarYUV) = item else {
                    continue
                }

                try autoreleasepool {
                    // Bound VideoToolbox internal pending frame depth to keep 4K IOSurface memory flat.
                    while !cancelFlag.withLock({ $0 }) {
                        if let asyncErr = vtCallbackError.withLock({ $0 }) {
                            throw asyncErr
                        }
                        let pending = pendingFrameCount(for: session)
                        if pending <= 32 {
                            break
                        }
                        Darwin.usleep(1000)
                    }
                    if cancelFlag.withLock({ $0 }) {
                        throw CancellationError()
                    }

                    var maybePixelBuffer: CVPixelBuffer?
                    let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pixelBufferPool, &maybePixelBuffer)
                    guard poolStatus == kCVReturnSuccess, let pixelBuffer = maybePixelBuffer else {
                        throw EngineError.videoToolboxFailed("CVPixelBufferPoolCreatePixelBuffer failed (status \(poolStatus)).")
                    }

                    try populateP010PixelBuffer(
                        pixelBuffer,
                        from: planarYUV,
                        width: width,
                        height: height,
                        pixelFormat: streamInfo.pixelFormat
                    )
                    CVBufferSetAttachments(pixelBuffer, cfAttachments, .shouldPropagate)

                    // Align PTS cleanly to 0-based output timeline matching writer.startSession(atSourceTime: .zero).
                    let pts = CMTime(value: submittedFrames * frameStep, timescale: timescale)
                    let encodeStatus = VTCompressionSessionEncodeFrame(
                        session,
                        imageBuffer: pixelBuffer,
                        presentationTimeStamp: pts,
                        duration: frameDuration,
                        frameProperties: nil,
                        infoFlagsOut: nil
                    ) { status, infoFlags, sampleBuffer in
                        if status != noErr {
                            let err = EngineError.videoToolboxFailed("VTCompressionSession output error (OSStatus \(status)).")
                            vtCallbackError.withLock { existing in
                                if existing == nil { existing = err }
                            }
                            encodedChannel.fail(err)
                            inputChannel.fail(err)
                            return
                        }
                        guard !infoFlags.contains(.frameDropped), let sampleBuffer else {
                            return
                        }
                        // VideoToolbox hands off an immutable compressed CMSampleBuffer exclusively to the output handler.
                        nonisolated(unsafe) let transferredSample = sampleBuffer
                        let readySample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: transferredSample)
                        do {
                            try encodedChannel.sendBlocking(readySample)
                        } catch {
                            vtCallbackError.withLock { existing in
                                if existing == nil { existing = error }
                            }
                            inputChannel.fail(error)
                        }
                    }

                    guard encodeStatus == noErr else {
                        throw EngineError.videoToolboxFailed("VTCompressionSessionEncodeFrame failed (OSStatus \(encodeStatus)).")
                    }
                    submittedFrames += 1
                }
            }

            if cancelFlag.withLock({ $0 }) {
                throw CancellationError()
            }

            // Flush all buffered B-frames synchronously before closing the encoded sample channel.
            let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            if completeStatus != noErr {
                throw EngineError.videoToolboxFailed("VTCompressionSessionCompleteFrames failed (OSStatus \(completeStatus)).")
            }

            if let asyncErr = vtCallbackError.withLock({ $0 }) {
                throw asyncErr
            }

            encodedChannel.finish()

            if cancelFlag.withLock({ $0 }) {
                return .failure(CancellationError())
            }
            return .success(submittedFrames)
        } catch {
            encodedChannel.fail(error)
            inputChannel.fail(error)
            if cancelFlag.withLock({ $0 }) || error is CancellationError {
                return .failure(CancellationError())
            }
            if let asyncErr = vtCallbackError.withLock({ $0 }) {
                return .failure(asyncErr)
            }
            return .failure(error)
        }
    }

    internal static func createCompressionSession(
        width: Int,
        height: Int,
        fpsNumerator: Int,
        fpsDenominator: Int,
        qualityFactor: Float,
        onLog: (@Sendable (LogLevel, String) -> Void)?
    ) throws -> VTCompressionSession {
        try autoreleasepool {
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let sourceAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]

        var maybeSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &maybeSession
        )
        guard createStatus == noErr, let session = maybeSession else {
            throw EngineError.videoToolboxFailed("VTCompressionSessionCreate failed (OSStatus \(createStatus)).")
        }

        // 1. Apply sanitized macOS 27 ConsistentQuality preset dictionary (stripping streaming VBV/bitrate
        //    caps while retaining LookAheadFrames and other quality keys) when supported by the encoder.
        //    Bridge via NSDictionary/[String: Any] because CFString keys bridge to String in Swift.
        var consistentQualitySupported = false
        var presetApplied = false
        var lookAheadConfigured = false
        if let supportedPresetsRef = copySessionProperty(session, key: kVTCompressionPropertyKey_SupportedPresetDictionaries),
           let presetsDict = supportedPresetsRef as? NSDictionary,
           let consistentQualityDict = presetsDict[kVTCompressionPreset_ConsistentQuality as String] as? NSDictionary {
            consistentQualitySupported = true
            let sanitizedPreset = sanitizedConsistentQualityPreset(consistentQualityDict)
            if sanitizedPreset.isEmpty {
                presetApplied = true
            } else {
                let applyStatus = VTSessionSetProperties(session, propertyDictionary: sanitizedPreset as CFDictionary)
                if applyStatus == noErr {
                    presetApplied = true
                    if sanitizedPreset[kVTCompressionPropertyKey_SuggestedLookAheadFrameCount as String] != nil {
                        lookAheadConfigured = true
                    }
                } else {
                    onLog?(.warning, "VideoToolbox sanitized ConsistentQuality preset returned OSStatus \(applyStatus); applying explicit properties.")
                }
            }
        }

        // Opportunistically request look-ahead analysis when no preset provided it (e.g. paravirtualized
        // VM encoders that omit ConsistentQuality); ignore unsupported-property errors cleanly.
        if !lookAheadConfigured {
            _ = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_SuggestedLookAheadFrameCount,
                value: NSNumber(value: Self.defaultLookAheadFrameCount)
            )
        }

        // 2. Apply explicit Main10, quality, offline throughput, and Genshin/Charlotte colorimetry properties.
        func requireProperty(_ key: CFString, _ value: CFTypeRef, name: String) throws {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else {
                VTCompressionSessionInvalidate(session)
                throw EngineError.videoToolboxFailed("Failed to set \(name) (OSStatus \(status)).")
            }
        }

        try requireProperty(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel, name: "ProfileLevel (HEVC Main10)")

        // Only rely on macOS 27 ConstantQualityFactor when the encoder advertises ConsistentQuality;
        // paravirtualized VM encoders on older hosts can accept ConstantQualityFactor with noErr while
        // silently falling back to default bitrate control unless kVTCompressionPropertyKey_Quality is set.
        let rateControlLabel: String
        if consistentQualitySupported {
            let cqfStatus = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ConstantQualityFactor,
                value: NSNumber(value: qualityFactor)
            )
            if cqfStatus == noErr {
                rateControlLabel = String(format: "ConstantQualityFactor=%.2f", qualityFactor)
            } else if cqfStatus == kVTPropertyNotSupportedErr {
                onLog?(.warning, "kVTCompressionPropertyKey_ConstantQualityFactor unsupported on this encoder; falling back to kVTCompressionPropertyKey_Quality.")
                try requireProperty(kVTCompressionPropertyKey_Quality, NSNumber(value: qualityFactor), name: "Quality")
                rateControlLabel = String(format: "Quality=%.2f", qualityFactor)
            } else {
                VTCompressionSessionInvalidate(session)
                throw EngineError.videoToolboxFailed("Failed to set ConstantQualityFactor=\(qualityFactor) (OSStatus \(cqfStatus)).")
            }
        } else {
            onLog?(.info, "VideoToolbox ConsistentQuality preset unavailable on this encoder; using kVTCompressionPropertyKey_Quality.")
            try requireProperty(kVTCompressionPropertyKey_Quality, NSNumber(value: qualityFactor), name: "Quality")
            rateControlLabel = String(format: "Quality=%.2f", qualityFactor)
        }

        try requireProperty(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse, name: "RealTime")
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        try requireProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanTrue, name: "AllowFrameReordering")
        try requireProperty(kVTCompressionPropertyKey_AllowTemporalCompression, kCFBooleanTrue, name: "AllowTemporalCompression")
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 300))

        let fps = Double(max(1, fpsNumerator)) / Double(max(1, fpsDenominator))
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProgressiveScan, value: kCFBooleanTrue)

        // Exact Genshin Impact / Charlotte colorimetry: BT.709 primaries + transfer, SMPTE170M (ITU-R 601) matrix.
        try requireProperty(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, name: "ColorPrimaries")
        try requireProperty(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, name: "TransferFunction")
        try requireProperty(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4, name: "YCbCrMatrix")

        let prepStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepStatus == noErr else {
            VTCompressionSessionInvalidate(session)
            throw EngineError.videoToolboxFailed("VTCompressionSessionPrepareToEncodeFrames failed (OSStatus \(prepStatus)).")
        }

        let usingHardware = (copySessionProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder) as? NSNumber)?.boolValue ?? false
        let presetLabel = presetApplied ? "ConsistentQuality(uncapped)" : "default"
        onLog?(
            .info,
            String(
                format: "VideoToolbox HEVC Main10 initialized (%dx%d, hw=%@, preset=%@, %@)",
                width,
                height,
                usingHardware ? "true" : "false",
                presetLabel,
                rateControlLabel
            )
        )
        return session
        }
    }

    private static func createFallbackPixelBufferPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 6,
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var maybePool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelAttributes as CFDictionary,
            &maybePool
        )
        guard status == kCVReturnSuccess, let pool = maybePool else {
            throw EngineError.videoToolboxFailed("CVPixelBufferPoolCreate failed (status \(status)).")
        }
        return pool
    }

    /// Computes a reduced, overflow-safe `(timescale, frameStep)` pair for `CMTime`.
    internal static func makeFrameTiming(
        fpsNumerator: Int,
        fpsDenominator: Int
    ) throws -> (timescale: CMTimeScale, frameStep: Int64) {
        guard fpsNumerator > 0, fpsDenominator > 0 else {
            throw EngineError.videoToolboxFailed(
                "Invalid frame rate \(fpsNumerator)/\(fpsDenominator) (must be positive)."
            )
        }
        var a = fpsNumerator
        var b = fpsDenominator
        while b != 0 {
            let r = a % b
            a = b
            b = r
        }
        let g = max(1, a)
        let num = fpsNumerator / g
        let den = fpsDenominator / g
        guard num <= Int(Int32.max) else {
            throw EngineError.videoToolboxFailed(
                "Frame rate numerator \(fpsNumerator)/\(fpsDenominator) exceeds CMTimeScale limit (\(Int32.max))."
            )
        }
        let multiplier = (num < 1000 && num <= Int(Int32.max) / 1000 && den <= Int.max / 1000) ? 1000 : 1
        return (CMTimeScale(num * multiplier), Int64(den * multiplier))
    }

    internal static func copySessionProperty(_ session: VTCompressionSession, key: CFString) -> CFTypeRef? {
        var unmanaged: Unmanaged<CFTypeRef>?
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            VTSessionCopyProperty(session, key: key, allocator: kCFAllocatorDefault, valueOut: ptr)
        }
        guard status == noErr else { return nil }
        return unmanaged?.takeRetainedValue()
    }

    private static func pendingFrameCount(for session: VTCompressionSession) -> Int {
        autoreleasepool {
            guard let valueRef = copySessionProperty(session, key: kVTCompressionPropertyKey_NumberOfPendingFrames),
                  let number = valueRef as? NSNumber else {
                return 0
            }
            return number.intValue
        }
    }

    private static func runAssetWriterDrainer(
        encodedChannel: BoundedAsyncChannel<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>,
        inputChannel: BoundedAsyncChannel<InputItem>,
        outputMOVURL: URL,
        cancelFlag: OSAllocatedUnfairLock<Bool>,
        totalFramesBox: OSAllocatedUnfairLock<Int64>,
        onProgress: (@Sendable (_ currentFrame: Int64, _ totalFrames: Int64) -> Void)?
    ) async throws -> Int64 {
        var assetWriter: AVAssetWriter?
        var sampleReceiver: AVAssetWriterInput.SampleBufferReceiver?
        var writtenFrames: Int64 = 0

        do {
            while let sample = try await encodedChannel.receive() {
                if cancelFlag.withLock({ $0 }) || Task.isCancelled {
                    throw CancellationError()
                }

                if assetWriter == nil {
                    if FileManager.default.fileExists(atPath: outputMOVURL.path) {
                        try? FileManager.default.removeItem(at: outputMOVURL)
                    }
                    let writer = try AVAssetWriter(outputURL: outputMOVURL, fileType: .mov)
                    let input = AVAssetWriterInput(
                        mediaType: .video,
                        outputSettings: nil,
                        sourceFormatHint: sample.formatDescription
                    )
                    guard writer.canAdd(input) else {
                        throw EngineError.videoToolboxFailed("AVAssetWriter cannot add pass-through HEVC video input.")
                    }
                    let receiver = writer.inputReceiver(for: input)
                    try writer.start()
                    writer.startSession(atSourceTime: .zero)
                    assetWriter = writer
                    sampleReceiver = receiver
                }

                guard let receiver = sampleReceiver else {
                    throw EngineError.videoToolboxFailed("AVAssetWriter receiver state unexpectedly nil.")
                }

                try await receiver.append(sample)

                writtenFrames += 1
                let total = totalFramesBox.withLock { $0 }
                onProgress?(writtenFrames, total)
            }

            if cancelFlag.withLock({ $0 }) || Task.isCancelled {
                assetWriter?.cancelWriting()
                throw CancellationError()
            }

            guard let writer = assetWriter, let receiver = sampleReceiver else {
                throw EngineError.videoToolboxFailed("VideoToolbox produced zero encoded sample buffers.")
            }

            receiver.finish()
            await writer.finishWriting()

            guard writer.status == .completed else {
                let detail = writer.error?.localizedDescription ?? "status \(writer.status.rawValue)"
                throw EngineError.videoToolboxFailed("AVAssetWriter finishWriting failed: \(detail)")
            }

            return writtenFrames
        } catch {
            assetWriter?.cancelWriting()
            encodedChannel.fail(error)
            inputChannel.fail(error)
            throw error
        }
    }
}

// MARK: - FFmpeg Hard-Sub Frame Adapters for VideoToolbox Mode

/// Decodes a source `.ivf` video through FFmpeg's CoreText `libass` subtitle filter directly into
/// raw `yuv420p10le` frames so `--hard-sub --encoder-mode videotoolbox` runs natively on macOS 27
/// `VTCompressionSession` without requiring FFmpeg's `hevc_videotoolbox` encoder.
internal struct FFmpegHardSubFrameProcessor: VideoFrameProcessing, Sendable {
    let videoFilter: String
    let ffmpegRunner: FFmpegRunner

    func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let container = try IVFContainer(contentsOf: request.sourceVideoURL)
        let width = Int(container.header.width)
        let height = Int(container.header.height)
        let totalFrames = container.packets.count
        guard width > 0, height > 0, totalFrames > 0 else {
            throw EngineError.videoToolboxFailed("Invalid source IVF geometry (\(width)x\(height), \(totalFrames) frames).")
        }

        let fpsNum = max(1, Int(container.header.timebaseDenominator))
        let fpsDen = max(1, Int(container.header.timebaseNumerator))
        let info = VideoStreamInfo(
            width: width,
            height: height,
            fpsNumerator: fpsNum,
            fpsDenominator: fpsDen,
            frameCount: totalFrames,
            pixelFormat: .yuv420p10le
        )
        try await onHeader(info)

        let filterGraph = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=smpte170m:range=tv,\(videoFilter),format=yuv420p10le"
        let decodeArgs = [
            "-v", "error",
            "-i", request.sourceVideoURL.path,
            "-vf", filterGraph,
            "-fps_mode", "passthrough",
            "-f", "rawvideo",
            "-pix_fmt", "yuv420p10le",
            "pipe:1",
        ]
        let decoder = try ffmpegRunner.spawnTracked(
            executableURL: ffmpegURL,
            arguments: decodeArgs,
            pipeStdin: false,
            captureStdout: true,
            captureStderr: true
        )
        let grace = ffmpegRunner.terminationGracePeriod
        let stderrTask = Task<String, Never>(priority: .userInitiated) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: String(decoding: decoder.drainStderr(), as: UTF8.self))
                }
            }
        }

        let frameByteCount = info.pixelFormat.frameByteCount(width: width, height: height)
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        do {
            try await withTaskCancellationHandler {
                var frameIndex = 0
                while true {
                    if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                        throw CancellationError()
                    }
                    let raw = await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                        DispatchQueue.global(qos: .userInitiated).async {
                            continuation.resume(returning: decoder.readStdoutExactly(frameByteCount))
                        }
                    }
                    if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                        throw CancellationError()
                    }
                    if raw.isEmpty {
                        break
                    }
                    guard raw.count == frameByteCount else {
                        let exitCode = await Self.waitForExitOffPool(decoder)
                        let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                            throw CancellationError()
                        }
                        throw EngineError.ffmpegFailed(
                            context: "Hard-sub decode truncated at frame \(frameIndex) (\(raw.count)/\(frameByteCount) bytes)",
                            exitCode: exitCode,
                            stderr: stderrText
                        )
                    }
                    try await onFrame(frameIndex, raw)
                    frameIndex += 1
                }

                let exitCode = await Self.waitForExitOffPool(decoder)
                let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw CancellationError()
                }
                if exitCode != 0 {
                    throw EngineError.ffmpegFailed(
                        context: "Hard-sub subtitle filter failed",
                        exitCode: exitCode,
                        stderr: stderrText
                    )
                }
            } onCancel: {
                cancelFlag.withLock { $0 = true }
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = decoder.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            let isCancelled = Task.isCancelled || cancelFlag.withLock({ $0 }) || error is CancellationError
            _ = await Self.terminateOffPool(decoder, gracePeriod: grace)
            _ = await stderrTask.value
            if isCancelled {
                throw CancellationError()
            }
            throw error
        }
        _ = await stderrTask.value
    }

    private static func waitForExitOffPool(_ process: ManagedChildProcess) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: process.waitUntilExit())
            }
        }
    }

    private static func terminateOffPool(_ process: ManagedChildProcess, gracePeriod: TimeInterval) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: process.terminateAndReap(gracePeriod: gracePeriod))
            }
        }
    }
}

/// Pipes frames from an upstream ``VideoFrameProcessing`` (e.g., Metal restoration + ArtCNN upscale)
/// through FFmpeg's CoreText `libass` subtitle filter into raw `yuv420p10le` frames for
/// ``VideoToolboxEncoder`` when `--hard-sub` is combined with GPU processing.
internal struct FFmpegSubtitleFilterProcessor: VideoFrameProcessing, Sendable {
    let upstream: any VideoFrameProcessing
    let videoFilter: String
    let ffmpegRunner: FFmpegRunner

    private enum FilterChunk: Sendable {
        case header(Data)
        case frame(Data)
    }

    func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws {
        try Task.checkCancellation()

        let filterGraph = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=smpte170m:range=tv,\(videoFilter),format=yuv420p10le"
        let filterArgs = [
            "-v", "error",
            "-f", "yuv4mpegpipe",
            "-i", "pipe:0",
            "-vf", filterGraph,
            "-fps_mode", "passthrough",
            "-f", "rawvideo",
            "-pix_fmt", "yuv420p10le",
            "pipe:1",
        ]
        let filterProc = try ffmpegRunner.spawnTracked(
            executableURL: ffmpegURL,
            arguments: filterArgs,
            pipeStdin: true,
            captureStdout: true,
            captureStderr: true
        )
        let grace = ffmpegRunner.terminationGracePeriod
        let stderrTask = Task<String, Never>(priority: .userInitiated) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: String(decoding: filterProc.drainStderr(), as: UTF8.self))
                }
            }
        }

        let stdinChannel = BoundedAsyncChannel<FilterChunk>(capacity: 4)
        let stdoutChannel = BoundedAsyncChannel<Data>(capacity: 4)
        let frameByteCountBox = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let headerReady = DispatchSemaphore(value: 0)
        let frameMarker = Data("FRAME\n".utf8)
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let forcingTermination = OSAllocatedUnfairLock<Bool>(initialState: false)
        let writerPipeError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        let writerTask = Task<Void, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        filterProc.closeStdin()
                        continuation.resume()
                    }
                    do {
                        while let chunk = try stdinChannel.receiveBlocking() {
                            do {
                                switch chunk {
                                case .header(let hdr):
                                    try filterProc.writeStdin(hdr)
                                case .frame(let yuv):
                                    try filterProc.writeStdin(frameMarker)
                                    try filterProc.writeStdin(yuv)
                                }
                            } catch {
                                // Only record writerPipeError when FFmpeg closed stdin unexpectedly
                                // (not as a side effect of our own cancellation or error teardown).
                                if !forcingTermination.withLock({ $0 }) && !cancelFlag.withLock({ $0 }) {
                                    writerPipeError.withLock { existing in
                                        if existing == nil { existing = error }
                                    }
                                }
                                stdinChannel.fail(error)
                                stdoutChannel.fail(error)
                                return
                            }
                        }
                    } catch {
                        // Producer failed or task cancelled: exit cleanly.
                        return
                    }
                }
            }
        }

        let readerTask = Task<Void, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { continuation.resume() }
                    headerReady.wait()
                    if cancelFlag.withLock({ $0 }) {
                        stdoutChannel.cancel()
                        return
                    }
                    guard let frameBytes = frameByteCountBox.withLock({ $0 }), frameBytes > 0 else {
                        stdoutChannel.finish()
                        return
                    }
                    do {
                        while true {
                            let raw = filterProc.readStdoutExactly(frameBytes)
                            if cancelFlag.withLock({ $0 }) {
                                stdoutChannel.cancel()
                                return
                            }
                            if raw.isEmpty {
                                break
                            }
                            guard raw.count == frameBytes else {
                                if forcingTermination.withLock({ $0 }) {
                                    return
                                }
                                stdoutChannel.fail(EngineError.videoToolboxFailed(
                                    "Hard-sub filter stream truncated (\(raw.count)/\(frameBytes) bytes)."
                                ))
                                return
                            }
                            try stdoutChannel.sendBlocking(raw)
                        }
                        stdoutChannel.finish()
                    } catch {
                        if cancelFlag.withLock({ $0 }) {
                            stdoutChannel.cancel()
                            stdinChannel.cancel()
                        } else {
                            stdoutChannel.fail(error)
                            stdinChannel.fail(error)
                        }
                    }
                }
            }
        }

        let producerTask = Task<Void, any Error>(priority: .userInitiated) {
            do {
                try await upstream.processVideo(
                    request: request,
                    ffmpegURL: ffmpegURL,
                    onHeader: { info in
                        let outInfo = VideoStreamInfo(
                            width: info.width,
                            height: info.height,
                            fpsNumerator: info.fpsNumerator,
                            fpsDenominator: info.fpsDenominator,
                            frameCount: info.frameCount,
                            pixelFormat: .yuv420p10le
                        )
                        frameByteCountBox.withLock { $0 = outInfo.pixelFormat.frameByteCount(width: outInfo.width, height: outInfo.height) }
                        headerReady.signal()
                        try await onHeader(outInfo)
                        try await stdinChannel.send(.header(info.y4mHeader))
                    },
                    onFrame: { _, yuv in
                        try await stdinChannel.send(.frame(yuv))
                    }
                )
                stdinChannel.finish()
            } catch {
                headerReady.signal()
                if cancelFlag.withLock({ $0 }) || error is CancellationError {
                    stdinChannel.cancel()
                    stdoutChannel.cancel()
                } else {
                    stdinChannel.fail(error)
                    stdoutChannel.fail(error)
                }
                throw error
            }
        }

        do {
            try await withTaskCancellationHandler {
                var emittedIndex = 0
                while let filteredFrame = try await stdoutChannel.receive() {
                    if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                        throw CancellationError()
                    }
                    try await onFrame(emittedIndex, filteredFrame)
                    emittedIndex += 1
                }
                try await producerTask.value
                await writerTask.value
                await readerTask.value
                let exitCode = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: filterProc.waitUntilExit())
                    }
                }
                let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw CancellationError()
                }
                if exitCode != 0 {
                    throw EngineError.ffmpegFailed(
                        context: "Hard-sub subtitle filter failed",
                        exitCode: exitCode,
                        stderr: stderrText
                    )
                }
            } onCancel: {
                cancelFlag.withLock { $0 = true }
                forcingTermination.withLock { $0 = true }
                producerTask.cancel()
                stdinChannel.cancel()
                stdoutChannel.cancel()
                headerReady.signal()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = filterProc.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            // Snapshot whether FFmpeg itself triggered EPIPE BEFORE forced termination.
            let pipeFailedBeforeCatch = writerPipeError.withLock { $0 != nil }
            let isCancelled = Task.isCancelled || cancelFlag.withLock({ $0 }) || error is CancellationError
            forcingTermination.withLock { $0 = true }
            producerTask.cancel()
            if isCancelled {
                cancelFlag.withLock { $0 = true }
                stdinChannel.cancel()
                stdoutChannel.cancel()
            } else {
                stdinChannel.fail(error)
                stdoutChannel.fail(error)
            }
            headerReady.signal()

            // Terminate and reap filterProc FIRST to break any 2-pipe stall (stdin full while
            // stdout stopped reading) before joining producerTask / writerTask / readerTask!
            let exitCode = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: filterProc.terminateAndReap(gracePeriod: grace))
                }
            }
            _ = try? await producerTask.value
            await writerTask.value
            await readerTask.value
            let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)

            if isCancelled {
                throw CancellationError()
            }
            if pipeFailedBeforeCatch && exitCode != 0 {
                throw EngineError.ffmpegFailed(
                    context: "Hard-sub subtitle filter failed",
                    exitCode: exitCode,
                    stderr: stderrText
                )
            }
            throw error
        }
        _ = await stderrTask.value
    }
}
