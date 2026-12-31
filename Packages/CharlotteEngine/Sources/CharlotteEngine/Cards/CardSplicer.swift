// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import os

/// Lossless keyframe-bounded animated name-card splicer matching upstream `stages/splice.py`,
/// powered by `libcharlotte_cards.a`, `CardTextBurns`, 2-pass VP9 encoding, and zero-copy `IVFSplicer`.
public struct CardSplicer: Sendable {
    public let ffmpegRunner: FFmpegRunner

    public init(ffmpegRunner: FFmpegRunner) {
        self.ffmpegRunner = ffmpegRunner
    }

    /// Derives the FFmpeg `-r` frame-rate argument from an IVF header, falling back to `"30"`.
    public static func frameRateArgument(for header: IVFHeader) -> String {
        guard header.timebaseDenominator > 0, header.timebaseNumerator > 0 else {
            return "30"
        }
        if header.timebaseNumerator == 1 {
            return String(header.timebaseDenominator)
        }
        return "\(header.timebaseDenominator)/\(header.timebaseNumerator)"
    }

    /// Quantizes normalized float RGB samples into 8-bit `UInt8`, safely treating `NaN` / non-finite
    /// values as `0` rather than trapping.
    public static func quantizeRGBFloatToUInt8(_ source: [Float], into destination: inout [UInt8]) {
        precondition(destination.count == source.count)
        source.withUnsafeBufferPointer { src in
            destination.withUnsafeMutableBufferPointer { dst in
                for i in 0..<src.count {
                    let sample = src[i]
                    let clamped: Float = sample.isFinite ? min(max(sample, 0.0), 1.0) : 0.0
                    dst[i] = UInt8(clamped * 255.0 + 0.5)
                }
            }
        }
    }

    /// Builds exact upstream 2-pass `libvpx-vp9` arguments for re-encoding a card section (`stages/splice.py:vp9_args`).
    public static func vp9PassArguments(passNumber: Int, passLogBaseURL: URL) -> [String] {
        [
            "-v", "level+error",
            "-vf", "setparams=colorspace=smpte170m:range=tv",
            "-c:v", "libvpx-vp9",
            "-crf", "16",
            "-b:v", "0",
            "-g", "60",
            "-deadline", "good",
            "-cpu-used", "1",
            "-row-mt", "1",
            "-tile-columns", "2",
            "-threads", "16",
            "-pass", String(passNumber),
            "-passlogfile", passLogBaseURL.path,
        ]
    }

    /// Splices an animated name card into `videoURL` by re-encoding ONLY the keyframe-bounded VP9
    /// section covering `cardJob.frameRange` and zero-copy splicing with `CharlotteMedia.IVFSplicer`.
    public func spliceCard(
        videoURL: URL,
        cardJob: CardOverlayJob,
        registerIntermediate: (URL) -> Void,
        ffmpegURL: URL? = nil,
        onProgress: (@Sendable (_ current: Int64, _ total: Int64) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        let binary = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        let container = try IVFContainer(contentsOf: videoURL)
        let width = Int(container.header.width)
        let height = Int(container.header.height)
        guard width > 0, height > 0 else {
            throw EngineError.cardError("Invalid IVF dimensions \(width)x\(height) in \(videoURL.lastPathComponent).")
        }

        let context = try CardContext(
            dataDirectory: cardJob.cardsDataDirectory,
            stem: cardJob.stem,
            language: cardJob.language,
            width: width,
            height: height
        )
        defer { context.close() }

        let cardRange = context.metadata.frameRange
        let section = try container.cardSection(for: cardRange)
        let frameRateArg = Self.frameRateArgument(for: container.header)

        let stem = videoURL.deletingPathExtension().lastPathComponent
        let parent = videoURL.deletingLastPathComponent()

        let passLogBase = parent.appendingPathComponent("\(stem)_section", isDirectory: false)
        let logFile = parent.appendingPathComponent("\(stem)_section-0.log", isDirectory: false)
        let drawnFile = parent.appendingPathComponent("\(stem)_section.y4m", isDirectory: false)
        let sectionFile = parent.appendingPathComponent("\(stem)_section.ivf", isDirectory: false)
        let splicedFile = parent.appendingPathComponent("\(stem)_card.ivf", isDirectory: false)

        for file in [logFile, drawnFile, sectionFile, splicedFile] {
            registerIntermediate(file)
        }

        // Step 1: Decode section frames, composite card + libass burns off the cooperative pool, write drawn Y4M.
        try await renderCardSectionToY4M(
            videoURL: videoURL,
            section: section,
            cardRange: cardRange,
            width: width,
            height: height,
            frameRateArg: frameRateArg,
            context: context,
            cardJob: cardJob,
            outputY4MURL: drawnFile,
            ffmpegURL: binary,
            onProgress: onProgress
        )

        // Step 2: 2-pass VP9 encode of the drawn section.
        let totalSectionFrames = Int64(section.count)
        for passNumber in 1...2 {
            try Task.checkCancellation()
            var args = [
                "-y",
                "-hide_banner",
                "-nostats",
                "-progress", "pipe:2",
                "-f", "yuv4mpegpipe",
                "-i", drawnFile.path,
            ]
            args.append(contentsOf: Self.vp9PassArguments(passNumber: passNumber, passLogBaseURL: passLogBase))
            if passNumber == 1 {
                args += ["-f", "null", "-"]
            } else {
                args += ["-f", "ivf", sectionFile.path]
            }

            let result = try await ffmpegRunner.runRaw(
                executableURL: binary,
                arguments: args,
                captureStdout: false,
                captureStderr: true
            ) { line in
                if case .progress(let update) = FFmpegStderrParser.parse(line: line),
                   let frame = update.frame {
                    onProgress?(frame, totalSectionFrames)
                }
            }

            if result.exitCode != 0 {
                throw EngineError.ffmpegFailed(
                    context: "VP9 card splice pass \(passNumber) failed",
                    exitCode: result.exitCode,
                    stderr: result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }

        // Remove large raw Y4M promptly once VP9 2-pass finishes.
        try? FileManager.default.removeItem(at: drawnFile)

        // Step 3: Zero-copy memory-mapped IVF packet splice preserving every original timestamp.
        let replacement = try IVFContainer(contentsOf: sectionFile)
        try IVFSplicer.splice(
            original: container,
            replacement: replacement,
            section: section,
            outputURL: splicedFile
        )
        return splicedFile
    }

    // MARK: - Private Section Decode + Rust Card Composite + Y4M Output

    private func renderCardSectionToY4M(
        videoURL: URL,
        section: Range<Int>,
        cardRange: Range<Int>,
        width: Int,
        height: Int,
        frameRateArg: String,
        context: CardContext,
        cardJob: CardOverlayJob,
        outputY4MURL: URL,
        ffmpegURL: URL,
        onProgress: (@Sendable (_ current: Int64, _ total: Int64) -> Void)?
    ) async throws {
        try Task.checkCancellation()

        let scriptASS = try context.generateTextASS()
        let burns = try CardTextBurns(
            stem: cardJob.stem,
            scriptASS: scriptASS,
            fontsDirectory: cardJob.fontsDirectory,
            scriptsDirectory: cardJob.scriptsDirectory,
            firstFrame: context.metadata.firstFrame,
            frameCount: context.metadata.frameCount,
            width: width,
            height: height,
            ffmpegRunner: ffmpegRunner,
            ffmpegURL: ffmpegURL
        )

        let decodeArgs = [
            "-v", "error",
            "-i", videoURL.path,
            "-vf", "scale=in_color_matrix=smpte170m:in_range=tv,format=rgb24",
            "-fps_mode", "passthrough",
            "-f", "rawvideo",
            "-pix_fmt", "rgb24",
            "pipe:1",
        ]
        let decoder: ManagedChildProcess
        do {
            decoder = try ffmpegRunner.spawnTracked(
                executableURL: ffmpegURL,
                arguments: decodeArgs,
                pipeStdin: false,
                captureStdout: true,
                captureStderr: true
            )
        } catch {
            burns.close()
            throw error
        }

        let encodeArgs = [
            "-y",
            "-v", "error",
            "-f", "rawvideo",
            "-pix_fmt", "rgb24",
            "-s", "\(width)x\(height)",
            "-r", frameRateArg,
            "-i", "pipe:0",
            "-vf", "scale=out_color_matrix=smpte170m:out_range=tv,format=yuv420p",
            "-f", "yuv4mpegpipe",
            outputY4MURL.path,
        ]
        let y4mWriter: ManagedChildProcess
        do {
            y4mWriter = try ffmpegRunner.spawnTracked(
                executableURL: ffmpegURL,
                arguments: encodeArgs,
                pipeStdin: true,
                captureStdout: false,
                captureStderr: true
            )
        } catch {
            burns.close()
            _ = decoder.terminateAndReap(gracePeriod: ffmpegRunner.terminationGracePeriod)
            throw error
        }

        let grace = ffmpegRunner.terminationGracePeriod
        let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let frameRGBBytes = width * height * 3
        let totalSectionFrames = Int64(section.count)

        // Execute all blocking POSIX pipe I/O and frame compositing on a dedicated GCD worker
        // thread so Swift Concurrency's cooperative thread pool is never blocked.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let stderrGroup = DispatchGroup()
                    let writerStderrBox = OSAllocatedUnfairLock<String>(initialState: "")

                    stderrGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = decoder.drainStderr()
                        stderrGroup.leave()
                    }
                    stderrGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let text = String(decoding: y4mWriter.drainStderr(), as: UTF8.self)
                        writerStderrBox.withLock { $0 = text }
                        stderrGroup.leave()
                    }

                    let inv255: Float = 1.0 / 255.0
                    var rgbFloats = [Float](repeating: 0, count: frameRGBBytes)
                    var rgbOutBytes = [UInt8](repeating: 0, count: frameRGBBytes)

                    do {
                        for frameIndex in 0..<section.upperBound {
                            if cancelledFlag.withLock({ $0 }) {
                                throw CancellationError()
                            }

                            let rawFrame = decoder.readStdoutExactly(frameRGBBytes)
                            guard rawFrame.count == frameRGBBytes else {
                                if cancelledFlag.withLock({ $0 }) {
                                    throw CancellationError()
                                }
                                throw EngineError.cardError(
                                    "Source video decode ended early at frame \(frameIndex) (needed \(section.upperBound))."
                                )
                            }

                            guard section.contains(frameIndex) else {
                                continue
                            }

                            if cardRange.contains(frameIndex) {
                                let cardFrameIndex = frameIndex - cardRange.lowerBound
                                rawFrame.withUnsafeBytes { raw in
                                    let src = raw.bindMemory(to: UInt8.self)
                                    rgbFloats.withUnsafeMutableBufferPointer { dst in
                                        for i in 0..<frameRGBBytes {
                                            dst[i] = Float(src[i]) * inv255
                                        }
                                    }
                                }

                                let (blackBurn, whiteBurn) = try burns.frame(at: cardFrameIndex)
                                try context.compositeFrameRGB(
                                    index: cardFrameIndex,
                                    rgb: &rgbFloats,
                                    textOverBlackRGB: blackBurn,
                                    textOverWhiteRGB: whiteBurn
                                )
                                Self.quantizeRGBFloatToUInt8(rgbFloats, into: &rgbOutBytes)
                                try y4mWriter.writeStdin(Data(rgbOutBytes))
                            } else {
                                try y4mWriter.writeStdin(rawFrame)
                            }

                            onProgress?(Int64(frameIndex - section.lowerBound + 1), totalSectionFrames)
                        }

                        burns.close()
                        _ = decoder.terminateAndReap(gracePeriod: grace)
                        decoder.closeStdout()
                        y4mWriter.closeStdin()

                        let writerExit = y4mWriter.waitUntilExit()
                        stderrGroup.wait()

                        if cancelledFlag.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                        } else if writerExit != 0 {
                            let errText = writerStderrBox.withLock { $0 }
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            continuation.resume(throwing: EngineError.ffmpegFailed(
                                context: "Card section Y4M write failed",
                                exitCode: writerExit,
                                stderr: errText
                            ))
                        } else {
                            continuation.resume(returning: ())
                        }
                    } catch {
                        burns.close()
                        _ = decoder.terminateAndReap(gracePeriod: grace)
                        decoder.closeStdout()
                        _ = y4mWriter.terminateAndReap(gracePeriod: grace)
                        stderrGroup.wait()
                        if cancelledFlag.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            DispatchQueue.global(qos: .userInitiated).async {
                burns.close()
                _ = decoder.terminateAndReap(gracePeriod: grace)
                _ = y4mWriter.terminateAndReap(gracePeriod: grace)
            }
        }
        try Task.checkCancellation()
    }
}
