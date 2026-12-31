// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import os

/// Constructs FFmpeg video encoding arguments (`libx265` 10-bit default + optional macOS 27 VideoToolbox)
/// and streams YUV4MPEG2 frames from a ``VideoFrameProcessing`` pipeline into FFmpeg via a bounded
/// asynchronous frame queue so GPU/decode and CPU encoding overlap concurrently.
public struct VideoEncoder: Sendable {
    /// Bounded frame queue depth decoupling frame production from FFmpeg stdin writes
    /// (~100 MB cap at 4K 10-bit YUV420P10, ~25 MB at 1080p).
    public static let defaultFrameQueueCapacity: Int = 4

    public let ffmpegRunner: FFmpegRunner

    public init(ffmpegRunner: FFmpegRunner) {
        self.ffmpegRunner = ffmpegRunner
    }

    /// Builds the `libass` CoreText subtitle filter graph matching upstream `stages/encode.py:subtitle_filter`.
    public static func subtitleFilter(subtitleURL: URL, fontURLs: [URL]) -> String {
        var graph = "ass=filename=\(FFmpegRunner.filterEscape(subtitleURL.path))"
        if let firstFont = fontURLs.first {
            let fontsDir = firstFont.deletingLastPathComponent().path
            graph += ":fontsdir=\(FFmpegRunner.filterEscape(fontsDir))"
        }
        return graph
    }

    /// Builds 10-bit `libx265` encoder arguments matching upstream `stages/encode.py:encode_args()` bit-for-bit.
    public static func x265EncodeArguments(
        crf: Double,
        preset: X265Preset,
        x265Params: String?,
        videoFilter: String?
    ) -> [String] {
        let resolvedParams = x265Params ?? RunOptions.defaultX265Params(for: preset)
        let fullParams = resolvedParams.isEmpty
            ? RunOptions.x265ColorTags
            : "\(resolvedParams):\(RunOptions.x265ColorTags)"

        var args: [String] = []
        if let videoFilter, !videoFilter.isEmpty {
            args += ["-vf", videoFilter]
        }
        args += [
            "-c:v", "libx265",
            "-pix_fmt", "yuv420p10le",
            "-profile:v", "main10",
            "-preset", preset.rawValue,
            "-crf", RunOptions.formatCRF(crf),
            "-color_range", "tv",
            "-x265-params", fullParams,
            "-c:a", "copy",
            "-c:s", "copy",
        ]
        return args
    }

    /// Builds macOS 27 hardware HEVC Main10 VideoToolbox arguments when `EncoderMode.videoToolboxFast` is chosen.
    public static func videoToolboxEncodeArguments(
        crf: Double,
        videoFilter: String?
    ) -> [String] {
        // Map x265 CRF (0..51, lower is higher quality) to VideoToolbox -q:v (1..100, higher is higher quality).
        let normalized = min(max(crf, RunOptions.minCRF), RunOptions.maxCRF)
        let quality = max(1, min(100, Int((100.0 - (normalized * 100.0 / 51.0)).rounded())))

        var args: [String] = []
        if let videoFilter, !videoFilter.isEmpty {
            args += ["-vf", videoFilter]
        }
        args += [
            "-c:v", "hevc_videotoolbox",
            "-profile:v", "main10",
            "-pix_fmt", "p010le",
            "-q:v", String(quality),
            "-color_primaries", "bt709",
            "-color_trc", "bt709",
            "-colorspace", "smpte170m",
            "-color_range", "tv",
            "-c:a", "copy",
            "-c:s", "copy",
        ]
        return args
    }

    /// Builds codec arguments according to `options.encoderMode`.
    public static func codecArguments(
        options: RunOptions,
        videoFilter: String?
    ) -> [String] {
        switch options.encoderMode {
        case .libx265:
            return x265EncodeArguments(
                crf: options.effectiveCRF,
                preset: options.effectivePreset,
                x265Params: options.x265Params,
                videoFilter: videoFilter
            )
        case .videoToolboxFast:
            return videoToolboxEncodeArguments(
                crf: options.effectiveCRF,
                videoFilter: videoFilter
            )
        }
    }

    private enum PipeChunk: Sendable {
        case header(Data)
        case frame(Data)
    }

    /// Streams raw YUV frames from `processor` into `ffmpeg -f yuv4mpegpipe -i pipe:0 <muxArgs>`
    /// across a bounded FIFO frame channel (`capacity: 4`) drained by a dedicated writer thread,
    /// while concurrently draining stderr for progress/log events.
    public func encodeWithProcessor(
        request: VideoProcessingRequest,
        processor: any VideoFrameProcessing,
        muxArguments: [String],
        ffmpegURL: URL? = nil,
        frameQueueCapacity: Int = VideoEncoder.defaultFrameQueueCapacity,
        onStageStart: (@Sendable (_ totalFrames: Int64) -> Void)? = nil,
        onProgress: (@Sendable (_ currentFrame: Int64, _ totalFrames: Int64) -> Void)? = nil,
        onLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let binary = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()

        var cmdArgs = [
            "-y",
            "-hide_banner",
            "-v", "level+info",
            "-nostats",
            "-progress", "pipe:2",
            "-f", "yuv4mpegpipe",
            "-i", "pipe:0",
        ]
        cmdArgs.append(contentsOf: muxArguments)

        let process = try ffmpegRunner.spawnTracked(
            executableURL: binary,
            arguments: cmdArgs,
            pipeStdin: true,
            captureStdout: false,
            captureStderr: true
        )
        let grace = ffmpegRunner.terminationGracePeriod
        let totalFramesBox = OSAllocatedUnfairLock<Int64>(initialState: 0)

        // Drain stderr on a dedicated GCD thread so Swift's cooperative pool is never blocked.
        let stderrTask = Task<String, Never>(priority: .userInitiated) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let data = process.drainStderr { line in
                        switch FFmpegStderrParser.parse(line: line) {
                        case .progress(let update):
                            if let frame = update.frame {
                                let total = totalFramesBox.withLock { $0 }
                                onProgress?(frame, total)
                            }
                        case .log(let level, let message):
                            onLog?(level, message)
                        case .progressMetadata, .empty:
                            break
                        }
                    }
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                }
            }
        }

        let frameChannel = BoundedAsyncChannel<PipeChunk>(capacity: max(1, frameQueueCapacity))
        let writerPipeError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        let forcingTermination = OSAllocatedUnfairLock<Bool>(initialState: false)
        let frameMarker = Data("FRAME\n".utf8)

        // Dedicated GCD writer thread drains the bounded channel into FFmpeg's stdin pipe so
        // frame production (decode + GPU) overlaps concurrently with multi-core libx265 encoding.
        let writerTask = Task<Void, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        process.closeStdin()
                        continuation.resume()
                    }
                    do {
                        while let chunk = try frameChannel.receiveBlocking() {
                            do {
                                switch chunk {
                                case .header(let headerData):
                                    try process.writeStdin(headerData)
                                case .frame(let planarYUV):
                                    try process.writeStdin(frameMarker)
                                    try process.writeStdin(planarYUV)
                                }
                            } catch {
                                // FFmpeg exited early or closed stdin (EPIPE): record writer pipe failure
                                // (unless we already initiated forced termination) and fail the channel
                                // immediately so the producer aborts without hanging.
                                if !forcingTermination.withLock({ $0 }) {
                                    writerPipeError.withLock { existing in
                                        if existing == nil { existing = error }
                                    }
                                }
                                frameChannel.fail(error)
                                return
                            }
                        }
                    } catch {
                        // Producer failed or task was cancelled: exit writer cleanly.
                        return
                    }
                }
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await processor.processVideo(
                    request: request,
                    ffmpegURL: binary,
                    onHeader: { info in
                        totalFramesBox.withLock { $0 = Int64(info.frameCount) }
                        onStageStart?(Int64(info.frameCount))
                        try await frameChannel.send(.header(info.y4mHeader))
                    },
                    onFrame: { _, planarYUV in
                        try Task.checkCancellation()
                        try await frameChannel.send(.frame(planarYUV))
                    }
                )
                frameChannel.finish()
            } onCancel: {
                forcingTermination.withLock { $0 = true }
                frameChannel.cancel()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = process.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            // Snapshot whether FFmpeg itself triggered EPIPE BEFORE we force-terminate it.
            let pipeFailedBeforeCatch = writerPipeError.withLock { $0 != nil }
            forcingTermination.withLock { $0 = true }
            frameChannel.fail(error)
            // Terminate and reap ffmpeg FIRST so any writerTask blocked in writeStdin unblocks
            // immediately instead of deadlocking when the producer fails on a full pipe.
            let exitCode = await Self.terminateOffPool(process, gracePeriod: grace)
            await writerTask.value
            let stderrText = await stderrTask.value

            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            // If the failure originated from FFmpeg crashing/closing stdin (EPIPE), surface
            // FFmpeg's real exit code and stderr rather than a raw POSIX EPIPE error.
            if pipeFailedBeforeCatch && exitCode != 0 {
                throw EngineError.ffmpegFailed(
                    context: "Video encoding failed",
                    exitCode: exitCode,
                    stderr: stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            throw error
        }

        // Wait for writer to drain remaining <= frameQueueCapacity buffered frames and close stdin,
        // handling late cancellation cleanly while FFmpeg finishes flushing.
        let exitCode: Int32 = await withTaskCancellationHandler {
            await writerTask.value
            return await Self.waitForExitOffPool(process)
        } onCancel: {
            forcingTermination.withLock { $0 = true }
            frameChannel.cancel()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = process.terminateAndReap(gracePeriod: grace)
            }
        }
        let stderrText = await stderrTask.value

        if Task.isCancelled {
            throw CancellationError()
        }
        if exitCode != 0 {
            throw EngineError.ffmpegFailed(
                context: "Video encoding failed",
                exitCode: exitCode,
                stderr: stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if let pipeError = writerPipeError.withLock({ $0 }) {
            throw pipeError
        }
    }

    /// Re-encodes directly from `sourceVideoURL` via FFmpeg (used when only `--hard-sub` is active
    /// without GPU restoration, upscaling, or name cards).
    public func encodeDirectly(
        sourceVideoURL: URL,
        totalFrames: Int64,
        muxArguments: [String],
        ffmpegURL: URL? = nil,
        onProgress: (@Sendable (_ currentFrame: Int64, _ totalFrames: Int64) -> Void)? = nil,
        onLog: (@Sendable (LogLevel, String) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let binary = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        var args = [
            "-y",
            "-hide_banner",
            "-v", "level+info",
            "-nostats",
            "-progress", "pipe:2",
            "-i", sourceVideoURL.path,
        ]
        args.append(contentsOf: muxArguments)

        let result = try await ffmpegRunner.runRaw(
            executableURL: binary,
            arguments: args,
            captureStdout: false,
            captureStderr: true
        ) { line in
            switch FFmpegStderrParser.parse(line: line) {
            case .progress(let update):
                if let frame = update.frame {
                    onProgress?(frame, totalFrames)
                }
            case .log(let level, let message):
                onLog?(level, message)
            case .progressMetadata, .empty:
                break
            }
        }

        if result.exitCode != 0 {
            throw EngineError.ffmpegFailed(
                context: "Video encoding failed",
                exitCode: result.exitCode,
                stderr: result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    // MARK: - Off-Cooperative-Pool Process Wait/Terminate Helpers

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
