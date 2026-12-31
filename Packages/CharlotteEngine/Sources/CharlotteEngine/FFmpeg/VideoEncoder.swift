// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import os

/// Constructs FFmpeg video encoding arguments (`libx265` 10-bit default + optional macOS 27 VideoToolbox)
/// and streams YUV4MPEG2 frames from a ``VideoFrameProcessing`` pipeline into FFmpeg.
public struct VideoEncoder: Sendable {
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

    /// Streams raw YUV frames from `processor` into `ffmpeg -f yuv4mpegpipe -i pipe:0 <muxArgs>`
    /// while concurrently draining stderr for progress/log events.
    public func encodeWithProcessor(
        request: VideoProcessingRequest,
        processor: any VideoFrameProcessing,
        muxArguments: [String],
        ffmpegURL: URL? = nil,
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
        let stderrTask = Task.detached(priority: .userInitiated) { () -> String in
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
            return String(decoding: data, as: UTF8.self)
        }

        let frameMarker = Data("FRAME\n".utf8)
        do {
            try await withTaskCancellationHandler {
                try await processor.processVideo(
                    request: request,
                    ffmpegURL: binary,
                    onHeader: { info in
                        totalFramesBox.withLock { $0 = Int64(info.frameCount) }
                        onStageStart?(Int64(info.frameCount))
                        try process.writeStdin(info.y4mHeader)
                    },
                    onFrame: { _, planarYUV in
                        try Task.checkCancellation()
                        try process.writeStdin(frameMarker)
                        try process.writeStdin(planarYUV)
                    }
                )
                process.closeStdin()
            } onCancel: {
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = process.terminateAndReap(gracePeriod: grace)
                }
            }
        } catch {
            _ = process.terminateAndReap(gracePeriod: grace)
            _ = await stderrTask.value
            throw error
        }

        let exitCode = await Task.detached(priority: .userInitiated) {
            process.waitUntilExit()
        }.value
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
}
