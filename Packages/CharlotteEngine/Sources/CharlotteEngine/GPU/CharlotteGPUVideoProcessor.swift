// SPDX-License-Identifier: GPL-3.0-only

import CharlotteGPU
import CharlotteMedia
import Foundation
import os

/// Resolves bundled MIT-licensed ArtCNN `.onnx` weights (`ArtCNN_R8F64.onnx`, `ArtCNN_R16F96.onnx`,
/// and `ArtCNN_R8F64_Chroma.onnx`) for both `Charlotte.app` and standalone/embedded `charlotte-cli` invocations.
///
/// Resolution priority order:
/// 1. Explicit environment override (`CHARLOTTE_MODEL_PATH` for luma models, `CHARLOTTE_CHROMA_MODEL_PATH` for chroma)
/// 2. `Bundle.main` resources (`Contents/Resources/Models/<fileName>` or `Contents/Resources/<fileName>`)
/// 3. `<executableDirectory>/../Resources/Models/<fileName>` (handles `Contents/Helpers/charlotte-cli` inside `Charlotte.app`)
/// 4. Repository `App/Resources/Models/<fileName>` (walking upward from executable directory and working directory)
public struct ArtCNNModelLocator: Sendable {
    public static let defaultFileName = UpscaleModel.r8f64.fileName
    public static let r16f96FileName = UpscaleModel.r16f96.fileName
    public static let r8f64ChromaFileName = "ArtCNN_R8F64_Chroma.onnx"

    public let environment: [String: String]
    public let bundleResourceURL: URL?
    public let executableURL: URL?
    public let workingDirectoryURL: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        executableURL: URL? = Bundle.main.executableURL,
        workingDirectoryURL: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    ) {
        self.environment = environment
        self.bundleResourceURL = bundle.resourceURL
        self.executableURL = executableURL
        self.workingDirectoryURL = workingDirectoryURL
    }

    public init(
        environment: [String: String],
        bundleResourceURL: URL?,
        executableURL: URL?,
        workingDirectoryURL: URL
    ) {
        self.environment = environment
        self.bundleResourceURL = bundleResourceURL
        self.executableURL = executableURL
        self.workingDirectoryURL = workingDirectoryURL
    }

    /// Convenience static lookup for the default `ArtCNN_R8F64.onnx` model.
    public static func locate(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        ArtCNNModelLocator(environment: environment, bundle: bundle).locate(model: .r8f64)
    }

    /// Convenience static lookup for a specific luma ``UpscaleModel``.
    public static func locate(
        model: UpscaleModel,
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        ArtCNNModelLocator(environment: environment, bundle: bundle).locate(model: model)
    }

    /// Convenience static lookup for the bundled `ArtCNN_R8F64_Chroma.onnx` model.
    public static func locateChromaModel(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        ArtCNNModelLocator(environment: environment, bundle: bundle).locateChromaModel()
    }

    /// Resolves the default `ArtCNN_R8F64.onnx` file according to the priority order, or `nil`.
    public func locate() -> URL? {
        locate(model: .r8f64)
    }

    /// Resolves the `.onnx` file for `model` (`CHARLOTTE_MODEL_PATH` overrides any bundled model).
    public func locate(model: UpscaleModel) -> URL? {
        locate(fileName: model.fileName, environmentOverrideKey: "CHARLOTTE_MODEL_PATH")
    }

    /// Resolves `ArtCNN_R8F64_Chroma.onnx` (`CHARLOTTE_CHROMA_MODEL_PATH` overrides bundled chroma model).
    public func locateChromaModel() -> URL? {
        locate(fileName: Self.r8f64ChromaFileName, environmentOverrideKey: "CHARLOTTE_CHROMA_MODEL_PATH")
    }

    /// Resolves the first existing `fileName` according to the priority order, or `nil`.
    public func locate(fileName: String, environmentOverrideKey: String? = nil) -> URL? {
        // 1. Explicit environment variable override.
        if let overrideKey = environmentOverrideKey,
           let raw = environment[overrideKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: false)
            if Self.isRegularFile(at: url) {
                return url.standardizedFileURL
            }
        }

        // 2. Main bundle Resources/Models/<fileName> or Resources/<fileName>.
        if let resourceURL = bundleResourceURL {
            let candidates = [
                resourceURL
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false),
                resourceURL
                    .appendingPathComponent(fileName, isDirectory: false),
            ]
            for candidate in candidates where Self.isRegularFile(at: candidate) {
                return candidate.standardizedFileURL
            }
        }

        // 3. Relative to executable (e.g. Charlotte.app/Contents/Helpers/charlotte-cli -> ../Resources/Models/...).
        if let execDir = executableURL?.deletingLastPathComponent() {
            let siblingCandidates = [
                execDir
                    .deletingLastPathComponent()
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false),
                execDir
                    .deletingLastPathComponent()
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false),
                execDir
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false),
            ]
            for candidate in siblingCandidates where Self.isRegularFile(at: candidate) {
                return candidate.standardizedFileURL
            }
        }

        // 4. Repository App/Resources/Models/<fileName> (walking upward from executable and cwd).
        var searchOrigins: [URL] = [workingDirectoryURL]
        if let execDir = executableURL?.deletingLastPathComponent() {
            searchOrigins.insert(execDir, at: 0)
        }
        for origin in searchOrigins {
            if let found = Self.findRepoModel(fileName: fileName, startingAt: origin) {
                return found
            }
        }

        return nil
    }

    private static func findRepoModel(fileName: String, startingAt startDirectory: URL) -> URL? {
        var current = startDirectory.standardizedFileURL
        for _ in 0..<8 {
            let candidate = current
                .appendingPathComponent("App", isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)
            if isRegularFile(at: candidate) {
                return candidate.standardizedFileURL
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    private static func isRegularFile(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

/// Shared native Apple Silicon `VideoFrameProcessing` backend used by both `Charlotte.app`
/// and headless `charlotte-cli`.
///
/// Bridges `CharlotteEngine` to `CharlotteGPU` (`MetalRestorationPipeline`, `ArtCNNUpscaler`
/// via `MPSGraph`, `ChromaPreservingYUVConverter`) plus `libcharlotte_cards.a` name-card compositing
/// across a bounded 4-stage concurrent pipeline:
/// 1. **Decode stage** (`cap = 3`): dedicated thread decoding raw 8-bit YUV420 frames ahead of GPU.
/// 2. **GPU stage** (`cap = 3`): dedicated thread running zero-copy single-command-buffer
///    `restoreRawYUV420P8ToGPUBuffers(waitUntilCompleted: false)` -> `upscaleGPUPhase`.
/// 3. **Post / Dither / Card stage**: dedicated post queue running fast `UnsafePointer`
///    `finishDitherToContiguousYUV420P10` (overlapping Frame N CPU dither with Frame N+1 GPU
///    `MPSGraph`) plus optional Rust animated name-card compositing at target resolution.
/// 4. **Encoder stage**: downstream `VideoEncoder` (`libx265`, `cap = 4`) or native macOS 27
///    `VideoToolboxEncoder` (`cap = 4`).
///
/// Stage ordering matches upstream `stages/encode.py` verbatim with zero quality regression:
/// `VP9 Decode -> Metal Restoration (source res) -> ArtCNN Upscale (target res) -> Animated Name Card Bake (target res) -> YUV420P10`
public final class CharlotteGPUVideoProcessor: VideoFrameProcessing, Sendable {
    private static let decodeQueueCapacity: Int = 3
    private static let gpuToPostQueueCapacity: Int = 3

    private struct DecodedFrame: Sendable {
        let frameIndex: Int
        let emittedIndex: Int
        let rawYUV420P8: Data
    }

    private enum GPUStagePayload: Sendable {
        case artCNN(ArtCNNGPUOutput)
        case restored(RestoredGPUBuffers)
        case yuv10Frame(YUV420Frame)
    }

    private struct GPUStageItem: Sendable {
        let frameIndex: Int
        let emittedIndex: Int
        let payload: GPUStagePayload
    }

    private struct UpscalerCacheKey: Hashable, Sendable {
        let lumaPath: String
        let chromaPath: String?
        let configuration: ArtCNNConfiguration
    }

    private struct UpscalerCacheState {
        var entries: [UpscalerCacheKey: ArtCNNUpscaler] = [:]
        var lruOrder: [UpscalerCacheKey] = []
    }

    private static let maxCachedUpscalers = 4

    private let gpuContext: GPUContext
    private let modelLocator: ArtCNNModelLocator
    private let lumaModelURLOverride: URL?
    private let chromaModelURLOverride: URL?
    private let ffmpegRunner: FFmpegRunner
    private let upscalerCache = OSAllocatedUnfairLock<UpscalerCacheState>(initialState: UpscalerCacheState())

    public init(
        gpuContext: GPUContext,
        modelLocator: ArtCNNModelLocator = ArtCNNModelLocator(),
        modelURL: URL? = nil,
        chromaModelURL: URL? = nil,
        ffmpegRunner: FFmpegRunner
    ) {
        self.gpuContext = gpuContext
        self.modelLocator = modelLocator
        self.lumaModelURLOverride = modelURL
        self.chromaModelURLOverride = chromaModelURL
        self.ffmpegRunner = ffmpegRunner
    }

    /// Convenience initializer creating a default Apple Silicon `GPUContext`.
    public convenience init(
        modelLocator: ArtCNNModelLocator = ArtCNNModelLocator(),
        modelURL: URL? = nil,
        chromaModelURL: URL? = nil,
        ffmpegRunner: FFmpegRunner = FFmpegRunner()
    ) throws {
        let context = try GPUContext()
        self.init(
            gpuContext: context,
            modelLocator: modelLocator,
            modelURL: modelURL,
            chromaModelURL: chromaModelURL,
            ffmpegRunner: ffmpegRunner
        )
    }

    /// Resolves `ArtCNN_R8F64.onnx` via ``ArtCNNModelLocator``.
    public static func locateBundledArtCNNModel(bundle: Bundle = .main) -> URL? {
        ArtCNNModelLocator.locate(bundle: bundle)
    }

    private func resolveUpscaler(
        model: UpscaleModel,
        chromaMode: ChromaUpscaleMode,
        precision: UpscalePrecision
    ) throws -> ArtCNNUpscaler {
        guard let resolvedLumaURL = lumaModelURLOverride ?? modelLocator.locate(model: model) else {
            throw EngineError.gpuProcessorUnavailable(
                reason: "\(model.fileName) model weights were not found. Set CHARLOTTE_MODEL_PATH or bundle \(model.fileName) in Resources/Models."
            )
        }

        let resolvedChromaURL: URL?
        switch chromaMode {
        case .lanczos3:
            resolvedChromaURL = nil
        case .artcnnR8F64Chroma:
            guard let foundChroma = chromaModelURLOverride ?? modelLocator.locateChromaModel() else {
                throw EngineError.gpuProcessorUnavailable(
                    reason: "\(ArtCNNModelLocator.r8f64ChromaFileName) model weights were not found. Set CHARLOTTE_CHROMA_MODEL_PATH or bundle \(ArtCNNModelLocator.r8f64ChromaFileName) in Resources/Models."
                )
            }
            resolvedChromaURL = foundChroma
        }

        let artPrecision: ArtCNNPrecision = (precision == .fp16) ? .fp16 : .fp32
        let config = ArtCNNConfiguration(precision: artPrecision, tiling: .auto)
        let cacheKey = UpscalerCacheKey(
            lumaPath: resolvedLumaURL.standardizedFileURL.path,
            chromaPath: resolvedChromaURL?.standardizedFileURL.path,
            configuration: config
        )

        if let cached = upscalerCache.withLock({ state -> ArtCNNUpscaler? in
            guard let existing = state.entries[cacheKey] else { return nil }
            if let idx = state.lruOrder.firstIndex(of: cacheKey) {
                state.lruOrder.remove(at: idx)
                state.lruOrder.append(cacheKey)
            }
            return existing
        }) {
            return cached
        }

        let chromaUpscaler: ArtCNNUpscaler?
        if let resolvedChromaURL {
            chromaUpscaler = try ArtCNNUpscaler(
                context: gpuContext,
                modelURL: resolvedChromaURL,
                configuration: config
            )
        } else {
            chromaUpscaler = nil
        }

        let built = try ArtCNNUpscaler(
            context: gpuContext,
            modelURL: resolvedLumaURL,
            configuration: config,
            chromaUpscaler: chromaUpscaler
        )

        upscalerCache.withLock { state in
            if let idx = state.lruOrder.firstIndex(of: cacheKey) {
                state.lruOrder.remove(at: idx)
            }
            state.entries[cacheKey] = built
            state.lruOrder.append(cacheKey)
            while state.lruOrder.count > Self.maxCachedUpscalers {
                let evicted = state.lruOrder.removeFirst()
                state.entries.removeValue(forKey: evicted)
            }
        }
        return built
    }

    public func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws {
        try Task.checkCancellation()

        let container = try IVFContainer(contentsOf: request.sourceVideoURL)
        let srcWidth = Int(container.header.width)
        let srcHeight = Int(container.header.height)
        let totalFrames = container.packets.count
        guard srcWidth > 0, srcHeight > 0, totalFrames > 0 else {
            throw EngineError.gpuProcessorUnavailable(
                reason: "Invalid source IVF geometry (\(srcWidth)x\(srcHeight), \(totalFrames) frames)."
            )
        }

        let effectiveRange: Range<Int>
        if let requested = request.frameRange {
            let lower = min(max(0, requested.lowerBound), totalFrames)
            let upper = min(max(lower, requested.upperBound), totalFrames)
            effectiveRange = lower..<upper
        } else {
            effectiveRange = 0..<totalFrames
        }
        guard !effectiveRange.isEmpty else {
            throw EngineError.gpuProcessorUnavailable(
                reason: "Requested frameRange is empty for \(request.sourceVideoURL.lastPathComponent)."
            )
        }

        let targetHeight = request.upscaleHeight ?? srcHeight
        let targetWidth = (srcWidth * targetHeight) / srcHeight
        let fpsNum = max(1, Int(container.header.timebaseDenominator))
        let fpsDen = max(1, Int(container.header.timebaseNumerator))

        let restoration: MetalRestorationPipeline? = request.applyRestoration
            ? MetalRestorationPipeline(context: gpuContext)
            : nil

        // Strictly bypass ALL Luma and Chroma ArtCNN neural networks when not upscaling (1080p).
        let upscaler: ArtCNNUpscaler?
        if request.upscaleHeight != nil {
            upscaler = try resolveUpscaler(
                model: request.upscaleModel,
                chromaMode: request.chromaUpscaleMode,
                precision: request.upscalePrecision
            )
        } else {
            upscaler = nil
        }

        // Hoist reusable Metal stages outside the per-frame loop.
        let finalize10Stage: Finalize10BitStage? = (restoration == nil && upscaler == nil)
            ? Finalize10BitStage(context: gpuContext)
            : nil
        let chromaConverter = ChromaPreservingYUVConverter(context: gpuContext)

        // Open animated name-card context & libass text burns at TARGET resolution (after upscale!),
        // matching upstream `restore -> upscale -> card bake`.
        var cardContext: CardContext?
        var cardBurns: CardTextBurns?
        if let cardJob = request.cardOverlay {
            let ctx = try CardContext(
                dataDirectory: cardJob.cardsDataDirectory,
                stem: cardJob.stem,
                language: cardJob.language,
                width: targetWidth,
                height: targetHeight
            )
            do {
                let ass = try ctx.generateTextASS()
                let burns = try CardTextBurns(
                    stem: cardJob.stem,
                    scriptASS: ass,
                    fontsDirectory: cardJob.fontsDirectory,
                    scriptsDirectory: cardJob.scriptsDirectory,
                    firstFrame: ctx.metadata.firstFrame,
                    frameCount: ctx.metadata.frameCount,
                    width: targetWidth,
                    height: targetHeight,
                    ffmpegRunner: ffmpegRunner,
                    ffmpegURL: ffmpegURL
                )
                cardContext = ctx
                cardBurns = burns
            } catch {
                ctx.close()
                throw error
            }
        }
        defer {
            cardBurns?.close()
            cardContext?.close()
        }

        let outputInfo = VideoStreamInfo(
            width: targetWidth,
            height: targetHeight,
            fpsNumerator: fpsNum,
            fpsDenominator: fpsDen,
            frameCount: effectiveRange.count,
            pixelFormat: .yuv420p10le
        )
        try await onHeader(outputInfo)

        let decodeArgs = [
            "-v", "error",
            "-i", request.sourceVideoURL.path,
            "-fps_mode", "passthrough",
            "-f", "rawvideo",
            "-pix_fmt", "yuv420p",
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

        // Drain decoder stderr on a dedicated GCD thread so Stage 1 can join synchronously without
        // blocking Swift's cooperative concurrency pool.
        let stderrGroup = DispatchGroup()
        let stderrBox = OSAllocatedUnfairLock<String>(initialState: "")
        stderrGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let text = String(decoding: decoder.drainStderr(), as: UTF8.self)
            stderrBox.withLock { $0 = text }
            stderrGroup.leave()
        }

        let yBytes = srcWidth * srcHeight
        let uvBytes = ((srcWidth + 1) / 2) * ((srcHeight + 1) / 2)
        let frameByteCount = yBytes + 2 * uvBytes
        let burnsForCancel = cardBurns

        let decodeChannel = BoundedAsyncChannel<DecodedFrame>(capacity: Self.decodeQueueCapacity)
        let gpuToPostChannel = BoundedAsyncChannel<GPUStageItem>(capacity: Self.gpuToPostQueueCapacity)
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

        let decodeQueue = DispatchQueue(label: "charlotte.pipeline.decode", qos: .userInitiated)
        let gpuQueue = DispatchQueue(label: "charlotte.pipeline.gpu", qos: .userInitiated)
        let postQueue = DispatchQueue(label: "charlotte.pipeline.post", qos: .userInitiated)

        // Stage 1: Dedicated VP9 Decode Worker -> decodeChannel (capacity 3)
        let decodeTask = Task<Result<Void, any Error>, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, any Error>, Never>) in
                decodeQueue.async {
                    do {
                        var emittedCount = 0
                        for frameIdx in 0..<effectiveRange.upperBound {
                            if cancelFlag.withLock({ $0 }) {
                                throw CancellationError()
                            }

                            let raw = decoder.readStdoutExactly(frameByteCount)
                            guard raw.count == frameByteCount else {
                                if cancelFlag.withLock({ $0 }) {
                                    throw CancellationError()
                                }
                                let exitCode = decoder.waitUntilExit()
                                stderrGroup.wait()
                                let stderrText = stderrBox.withLock { $0 }
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                throw EngineError.ffmpegFailed(
                                    context: "VP9 source decode ended early at frame \(frameIdx)/\(effectiveRange.upperBound) (\(raw.count)/\(frameByteCount) bytes)",
                                    exitCode: exitCode,
                                    stderr: stderrText
                                )
                            }

                            guard effectiveRange.contains(frameIdx) else {
                                continue
                            }

                            try decodeChannel.sendBlocking(DecodedFrame(
                                frameIndex: frameIdx,
                                emittedIndex: emittedCount,
                                rawYUV420P8: raw
                            ))
                            emittedCount += 1
                        }

                        if effectiveRange.upperBound < totalFrames {
                            // Partial range complete: stop decoder early without decoding trailing frames.
                            decoder.closeStdout()
                            _ = decoder.terminateAndReap(gracePeriod: grace)
                            stderrGroup.wait()
                        } else {
                            // Full clip decoded: verify clean decoder exit (no silent FFmpeg failure).
                            let exitCode = decoder.waitUntilExit()
                            stderrGroup.wait()
                            let stderrText = stderrBox.withLock { $0 }
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if exitCode != 0 && !cancelFlag.withLock({ $0 }) {
                                throw EngineError.ffmpegFailed(
                                    context: "VP9 source decode failed",
                                    exitCode: exitCode,
                                    stderr: stderrText
                                )
                            }
                        }

                        decodeChannel.finish()
                        continuation.resume(returning: .success(()))
                    } catch {
                        if cancelFlag.withLock({ $0 }) || error is CancellationError {
                            decodeChannel.cancel()
                            _ = decoder.terminateAndReap(gracePeriod: grace)
                            stderrGroup.wait()
                            continuation.resume(returning: .failure(CancellationError()))
                        } else {
                            decodeChannel.fail(error)
                            _ = decoder.terminateAndReap(gracePeriod: grace)
                            stderrGroup.wait()
                            continuation.resume(returning: .failure(error))
                        }
                    }
                }
            }
        }

        // Stage 2: Dedicated GPU Worker (Zero-Copy Single-CB Restore + MPSGraph ArtCNN) -> gpuToPostChannel (capacity 3)
        let gpuTask = Task<Result<Void, any Error>, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, any Error>, Never>) in
                gpuQueue.async {
                    do {
                        while let decoded = try decodeChannel.receiveBlocking() {
                            if cancelFlag.withLock({ $0 }) {
                                throw CancellationError()
                            }

                            let payload: GPUStagePayload = try autoreleasepool {
                                if let restoration, let upscaler {
                                    // Zero-copy GPU chain: waitUntilCompleted: false eliminates inter-stage CPU sync bubble!
                                    let restored = try restoration.restoreRawYUV420P8ToGPUBuffers(
                                        contiguousData: decoded.rawYUV420P8,
                                        width: srcWidth,
                                        height: srcHeight,
                                        colorMetadata: .genshinDefault,
                                        frameIndex: UInt32(decoded.frameIndex),
                                        waitUntilCompleted: false
                                    )
                                    let gpuOut = try upscaler.upscaleGPUPhase(from: restored, targetHeight: targetHeight)
                                    return .artCNN(gpuOut)
                                } else if let restoration {
                                    let restored = try restoration.restoreRawYUV420P8ToGPUBuffers(
                                        contiguousData: decoded.rawYUV420P8,
                                        width: srcWidth,
                                        height: srcHeight,
                                        colorMetadata: .genshinDefault,
                                        frameIndex: UInt32(decoded.frameIndex),
                                        waitUntilCompleted: false
                                    )
                                    return .restored(restored)
                                } else if let upscaler {
                                    let gpuOut = try upscaler.upscaleGPUPhase(
                                        rawYUV420P8: decoded.rawYUV420P8,
                                        width: srcWidth,
                                        height: srcHeight,
                                        colorMetadata: .genshinDefault,
                                        targetHeight: targetHeight
                                    )
                                    return .artCNN(gpuOut)
                                } else {
                                    let frame8 = try YUV420Frame(
                                        width: srcWidth,
                                        height: srcHeight,
                                        format: .yuv420p8,
                                        colorMetadata: .genshinDefault,
                                        contiguousData: decoded.rawYUV420P8
                                    )
                                    let finalized = try finalize10Stage!.finalize(
                                        frame: frame8,
                                        frameIndex: UInt32(decoded.frameIndex)
                                    )
                                    return .yuv10Frame(finalized)
                                }
                            }

                            try gpuToPostChannel.sendBlocking(GPUStageItem(
                                frameIndex: decoded.frameIndex,
                                emittedIndex: decoded.emittedIndex,
                                payload: payload
                            ))
                        }

                        gpuToPostChannel.finish()
                        continuation.resume(returning: .success(()))
                    } catch {
                        if cancelFlag.withLock({ $0 }) || error is CancellationError {
                            decodeChannel.cancel()
                            gpuToPostChannel.cancel()
                            continuation.resume(returning: .failure(CancellationError()))
                        } else {
                            decodeChannel.fail(error)
                            gpuToPostChannel.fail(error)
                            continuation.resume(returning: .failure(error))
                        }
                    }
                }
            }
        }

        // Stage 3: Post / Dither / Card Stage -> Stage 4 Encoder (`onFrame`)
        let lockedCardContext = cardContext
        let lockedCardBurns = cardBurns
        do {
            try await withTaskCancellationHandler {
                while let item = try await gpuToPostChannel.receive() {
                    try Task.checkCancellation()

                    let contiguousYUV: Data
                    if let ctx = lockedCardContext,
                       let burns = lockedCardBurns,
                       ctx.metadata.frameRange.contains(item.frameIndex) {
                        let cardFrameIdx = item.frameIndex - ctx.metadata.frameRange.lowerBound
                        let baseFrame: YUV420Frame = try await Self.runOnQueue(postQueue) {
                            try autoreleasepool {
                                switch item.payload {
                                case .artCNN(let gpuOut):
                                    return try upscaler!.finishDitherToFrame(gpuOut)
                                case .restored(let restored):
                                    return try restored.toYUV420Frame()
                                case .yuv10Frame(let frame):
                                    return frame
                                }
                            }
                        }

                        // Animated name card composite at TARGET resolution (after upscale!),
                        // preserving exact chroma fidelity with 8-iteration ChromaPreservingYUVConverter.
                        let rgbFrame = try await chromaConverter.convertYUV420ToRGB(baseFrame)
                        let compositedRGB: RGBFloatFrame = try await Self.runOnQueue(postQueue) {
                            try autoreleasepool {
                                var interleaved = rgbFrame.interleavedRGB()
                                let (blackBurn, whiteBurn) = try burns.frame(at: cardFrameIdx)
                                try ctx.compositeFrameRGB(
                                    index: cardFrameIdx,
                                    rgb: &interleaved,
                                    textOverBlackRGB: blackBurn,
                                    textOverWhiteRGB: whiteBurn
                                )
                                return try RGBFloatFrame(
                                    width: targetWidth,
                                    height: targetHeight,
                                    interleavedRGB: interleaved
                                )
                            }
                        }
                        let compositedYUV = try await chromaConverter.convertRGBToYUV420(
                            compositedRGB,
                            configuration: ChromaPreservingConfiguration(
                                iterations: 8,
                                matrix: .smpte170m,
                                targetFormat: .yuv420p10,
                                range: .limited
                            )
                        )
                        contiguousYUV = try await Self.runOnQueue(postQueue) {
                            compositedYUV.contiguousData()
                        }
                    } else {
                        // Fast zero-copy path: overlap CPU Floyd-Steinberg dithering or 3-memcpy packing
                        // on Stage 3 thread while Stage 2 runs Frame N+1 on Apple Silicon GPU!
                        contiguousYUV = try await Self.runOnQueue(postQueue) {
                            try autoreleasepool {
                                switch item.payload {
                                case .artCNN(let gpuOut):
                                    return try upscaler!.finishDitherToContiguousYUV420P10(gpuOut)
                                case .restored(let restored):
                                    return try restored.toContiguousYUV420P10()
                                case .yuv10Frame(let frame):
                                    return frame.contiguousData()
                                }
                            }
                        }
                    }

                    try await onFrame(item.emittedIndex, contiguousYUV)
                }

                // Join Stage 1 & Stage 2 and propagate any trailing decoder or GPU errors cleanly.
                let decodeResult = await decodeTask.value
                let gpuResult = await gpuTask.value

                if Task.isCancelled || cancelFlag.withLock({ $0 }) {
                    throw CancellationError()
                }
                if case .failure(let gpuError) = gpuResult {
                    throw gpuError
                }
                if case .failure(let decodeError) = decodeResult {
                    throw decodeError
                }
            } onCancel: {
                cancelFlag.withLock { $0 = true }
                decodeChannel.cancel()
                gpuToPostChannel.cancel()
                DispatchQueue.global(qos: .userInitiated).async {
                    burnsForCancel?.close()
                    _ = decoder.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            let isCancelled = Task.isCancelled || cancelFlag.withLock({ $0 }) || error is CancellationError
            if isCancelled {
                cancelFlag.withLock { $0 = true }
                decodeChannel.cancel()
                gpuToPostChannel.cancel()
            } else {
                decodeChannel.fail(error)
                gpuToPostChannel.fail(error)
            }
            await Self.closeBurnsOffPool(burnsForCancel)
            await Self.terminateOffPool(decoder, gracePeriod: grace)
            _ = await decodeTask.value
            _ = await gpuTask.value
            await Self.waitForDispatchGroupOffPool(stderrGroup)
            if isCancelled {
                throw CancellationError()
            }
            throw error
        }

        await Self.closeBurnsOffPool(burnsForCancel)
        await Self.waitForDispatchGroupOffPool(stderrGroup)
    }

    // MARK: - Non-Cooperative-Pool Worker Helpers

    private static func runOnQueue<T: Sendable>(
        _ queue: DispatchQueue,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func terminateOffPool(_ process: ManagedChildProcess, gracePeriod: TimeInterval) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = process.terminateAndReap(gracePeriod: gracePeriod)
                continuation.resume()
            }
        }
    }

    private static func closeBurnsOffPool(_ burns: CardTextBurns?) async {
        guard let burns else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                burns.close()
                continuation.resume()
            }
        }
    }

    private static func waitForDispatchGroupOffPool(_ group: DispatchGroup) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                group.wait()
                continuation.resume()
            }
        }
    }
}
