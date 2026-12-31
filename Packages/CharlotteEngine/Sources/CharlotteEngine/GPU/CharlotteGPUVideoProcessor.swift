// SPDX-License-Identifier: GPL-3.0-only

import CharlotteGPU
import CharlotteMedia
import Foundation

/// Resolves the MIT-licensed `ArtCNN_R8F64.onnx` model weights for both `Charlotte.app`
/// and standalone/embedded `charlotte-cli` invocations.
///
/// Resolution priority order:
/// 1. `CHARLOTTE_MODEL_PATH` environment variable
/// 2. `Bundle.main` resources (`Contents/Resources/Models/ArtCNN_R8F64.onnx` or `Contents/Resources/ArtCNN_R8F64.onnx`)
/// 3. `<executableDirectory>/../Resources/Models/ArtCNN_R8F64.onnx` (handles `Contents/Helpers/charlotte-cli` inside `Charlotte.app`)
/// 4. Repository `App/Resources/Models/ArtCNN_R8F64.onnx` (walking upward from executable directory and working directory)
public struct ArtCNNModelLocator: Sendable {
    public static let defaultFileName = "ArtCNN_R8F64.onnx"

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

    /// Convenience static lookup using the default process environment and `Bundle.main`.
    public static func locate(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        ArtCNNModelLocator(environment: environment, bundle: bundle).locate()
    }

    /// Resolves the first existing `ArtCNN_R8F64.onnx` file according to the priority order, or `nil`.
    public func locate() -> URL? {
        // 1. Explicit CHARLOTTE_MODEL_PATH override.
        if let raw = environment["CHARLOTTE_MODEL_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: false)
            if Self.isRegularFile(at: url) {
                return url.standardizedFileURL
            }
        }

        // 2. Main bundle Resources/Models/ArtCNN_R8F64.onnx or Resources/ArtCNN_R8F64.onnx.
        if let resourceURL = bundleResourceURL {
            let candidates = [
                resourceURL
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent(Self.defaultFileName, isDirectory: false),
                resourceURL
                    .appendingPathComponent(Self.defaultFileName, isDirectory: false),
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
                    .appendingPathComponent(Self.defaultFileName, isDirectory: false),
                execDir
                    .deletingLastPathComponent()
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent(Self.defaultFileName, isDirectory: false),
                execDir
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent(Self.defaultFileName, isDirectory: false),
            ]
            for candidate in siblingCandidates where Self.isRegularFile(at: candidate) {
                return candidate.standardizedFileURL
            }
        }

        // 4. Repository App/Resources/Models/ArtCNN_R8F64.onnx (walking upward from executable and cwd).
        var searchOrigins: [URL] = [workingDirectoryURL]
        if let execDir = executableURL?.deletingLastPathComponent() {
            searchOrigins.insert(execDir, at: 0)
        }
        for origin in searchOrigins {
            if let found = Self.findRepoModel(startingAt: origin) {
                return found
            }
        }

        return nil
    }

    private static func findRepoModel(startingAt startDirectory: URL) -> URL? {
        var current = startDirectory.standardizedFileURL
        for _ in 0..<8 {
            let candidate = current
                .appendingPathComponent("App", isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent(Self.defaultFileName, isDirectory: false)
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
/// via `MPSGraph`, `ChromaPreservingYUVConverter`) plus `libcharlotte_cards.a` name-card compositing.
///
/// Pipeline stage ordering matches upstream `stages/encode.py` verbatim:
/// `VP9 Decode -> Metal Restoration (source res) -> ArtCNN Upscale (target res) -> Animated Name Card Bake (target res) -> YUV420P10`
public final class CharlotteGPUVideoProcessor: VideoFrameProcessing, Sendable {
    private let gpuContext: GPUContext
    private let modelURL: URL?
    private let ffmpegRunner: FFmpegRunner

    public init(
        gpuContext: GPUContext,
        modelURL: URL? = CharlotteGPUVideoProcessor.locateBundledArtCNNModel(),
        ffmpegRunner: FFmpegRunner
    ) {
        self.gpuContext = gpuContext
        self.modelURL = modelURL
        self.ffmpegRunner = ffmpegRunner
    }

    /// Convenience initializer creating a default Apple Silicon `GPUContext` and locating `ArtCNN_R8F64.onnx`.
    public convenience init(
        modelURL: URL? = ArtCNNModelLocator.locate(),
        ffmpegRunner: FFmpegRunner = FFmpegRunner()
    ) throws {
        let context = try GPUContext()
        self.init(gpuContext: context, modelURL: modelURL, ffmpegRunner: ffmpegRunner)
    }

    /// Resolves `ArtCNN_R8F64.onnx` via ``ArtCNNModelLocator``.
    public static func locateBundledArtCNNModel(bundle: Bundle = .main) -> URL? {
        ArtCNNModelLocator.locate(bundle: bundle)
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

        let upscaler: ArtCNNUpscaler?
        if request.upscaleHeight != nil {
            guard let modelURL else {
                throw EngineError.gpuProcessorUnavailable(
                    reason: "ArtCNN_R8F64.onnx model weights were not found. Set CHARLOTTE_MODEL_PATH or bundle ArtCNN_R8F64.onnx in Resources/Models."
                )
            }
            let precision: ArtCNNPrecision = (request.upscalePrecision == .fp16) ? .fp16 : .fp32
            let config = ArtCNNConfiguration(precision: precision, tiling: .auto)
            upscaler = try ArtCNNUpscaler(context: gpuContext, modelURL: modelURL, configuration: config)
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
        let stderrTask = Task.detached(priority: .userInitiated) {
            String(decoding: decoder.drainStderr(), as: UTF8.self)
        }

        let yBytes = srcWidth * srcHeight
        let uvBytes = ((srcWidth + 1) / 2) * ((srcHeight + 1) / 2)
        let frameByteCount = yBytes + 2 * uvBytes
        let burnsForCancel = cardBurns

        do {
            try await withTaskCancellationHandler {
                var emittedCount = 0
                for frameIdx in 0..<effectiveRange.upperBound {
                    try Task.checkCancellation()

                    // Offload blocking POSIX pipe read off Swift's cooperative thread pool.
                    let raw = try await Self.runBlockingIO {
                        decoder.readStdoutExactly(frameByteCount)
                    }
                    guard raw.count == frameByteCount else {
                        let exitCode = await Self.waitForExitOffPool(decoder)
                        let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw EngineError.ffmpegFailed(
                            context: "VP9 source decode ended early at frame \(frameIdx)/\(effectiveRange.upperBound) (\(raw.count)/\(frameByteCount) bytes)",
                            exitCode: exitCode,
                            stderr: stderrText
                        )
                    }

                    guard effectiveRange.contains(frameIdx) else {
                        continue
                    }

                    var frame = try YUV420Frame(
                        width: srcWidth,
                        height: srcHeight,
                        format: .yuv420p8,
                        colorMetadata: .genshinDefault,
                        contiguousData: raw
                    )

                    // 1. Metal restoration at source resolution -> YUV420P10
                    if let restoration {
                        frame = try await restoration.restore(frame: frame, frameIndex: UInt32(frameIdx))
                    }

                    // 2. ArtCNN MPSGraph super-resolution -> target resolution YUV420P10
                    if let upscaler {
                        frame = try await upscaler.upscale(frame: frame, targetHeight: targetHeight)
                    } else if frame.format == .yuv420p8, let finalize10Stage {
                        let promoted = frame.promotedTo16Bit()
                        frame = try finalize10Stage.finalize(frame: promoted, frameIndex: UInt32(frameIdx))
                    }

                    // 3. Animated name card composite at TARGET resolution (after upscale!),
                    //    using ctx.metadata.frameRange consistently with CardTextBurns.
                    if let ctx = cardContext,
                       let burns = cardBurns,
                       ctx.metadata.frameRange.contains(frameIdx) {
                        let cardFrameIdx = frameIdx - ctx.metadata.frameRange.lowerBound
                        let rgbFrame = try await chromaConverter.convertYUV420ToRGB(frame)
                        var interleaved = rgbFrame.interleavedRGB()
                        let (blackBurn, whiteBurn) = try await Self.runBlockingIO {
                            try burns.frame(at: cardFrameIdx)
                        }
                        try ctx.compositeFrameRGB(
                            index: cardFrameIdx,
                            rgb: &interleaved,
                            textOverBlackRGB: blackBurn,
                            textOverWhiteRGB: whiteBurn
                        )
                        let compositedRGB = try RGBFloatFrame(
                            width: targetWidth,
                            height: targetHeight,
                            interleavedRGB: interleaved
                        )
                        frame = try await chromaConverter.convertRGBToYUV420(
                            compositedRGB,
                            configuration: ChromaPreservingConfiguration(
                                iterations: 8,
                                matrix: .smpte170m,
                                targetFormat: .yuv420p10,
                                range: .limited
                            )
                        )
                    }

                    try await onFrame(emittedCount, frame.contiguousData())
                    emittedCount += 1
                }

                if effectiveRange.upperBound < totalFrames {
                    // Partial range complete: stop decoder early without decoding trailing frames.
                    decoder.closeStdout()
                    await Self.terminateOffPool(decoder, gracePeriod: grace)
                } else {
                    // Full clip decoded: verify clean decoder exit (no silent FFmpeg failure).
                    let exitCode = await Self.waitForExitOffPool(decoder)
                    let stderrText = await stderrTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if exitCode != 0 {
                        throw EngineError.ffmpegFailed(
                            context: "VP9 source decode failed",
                            exitCode: exitCode,
                            stderr: stderrText
                        )
                    }
                }
            } onCancel: {
                DispatchQueue.global(qos: .userInitiated).async {
                    burnsForCancel?.close()
                    _ = decoder.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            await Self.closeBurnsOffPool(burnsForCancel)
            await Self.terminateOffPool(decoder, gracePeriod: grace)
            _ = await stderrTask.value
            throw error
        }

        await Self.closeBurnsOffPool(burnsForCancel)
        _ = await stderrTask.value
    }

    // MARK: - Non-Cooperative-Pool Blocking I/O Helpers

    private static func runBlockingIO<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func waitForExitOffPool(_ process: ManagedChildProcess) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: process.waitUntilExit())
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
}
