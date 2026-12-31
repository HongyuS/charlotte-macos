// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import Foundation
import os

/// Dual black/white `libass` CoreText FFmpeg burner matching upstream `cards/bake.py:Burns`,
/// with deadlock-free deterministic `close()` process-group teardown.
public final class CardTextBurns: @unchecked Sendable {
    public static let fps: Double = 30.0

    public let width: Int
    public let height: Int
    public let frameCount: Int

    private let closedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let readerLock = NSLock()
    private var nextReadIndex: Int = 0
    private var waiting: [Int: (black: Data, white: Data)] = [:]

    private let blackProcess: ManagedChildProcess
    private let whiteProcess: ManagedChildProcess
    private let blackStderrTask: Task<String, Never>
    private let whiteStderrTask: Task<String, Never>
    private let gracePeriod: TimeInterval

    /// Writes `<stem>_card.ass` into `scriptsDirectory` and spawns two FFmpeg CoreText `libass`
    /// pipes burning text over solid black (`gray = 0`) and solid white (`gray = 255`).
    public init(
        stem: String,
        scriptASS: String,
        fontsDirectory: URL,
        scriptsDirectory: URL,
        firstFrame: Int,
        frameCount: Int,
        width: Int,
        height: Int,
        ffmpegRunner: FFmpegRunner,
        ffmpegURL: URL? = nil
    ) throws {
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.gracePeriod = ffmpegRunner.terminationGracePeriod

        let binary = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        let fm = FileManager.default
        try fm.createDirectory(at: scriptsDirectory, withIntermediateDirectories: true)

        let scriptURL = scriptsDirectory.appendingPathComponent("\(stem)_card.ass", isDirectory: false)
        try CharlotteFileOps.writeAtomically(Data(scriptASS.utf8), to: scriptURL)

        let graph = Self.burnFilterGraph(scriptURL: scriptURL, fontsDirectory: fontsDirectory)
        let itsoffset = String(
            format: "%.6f",
            locale: Locale(identifier: "en_US_POSIX"),
            Double(firstFrame) / Self.fps
        )
        let commandArgs = [
            "-v", "error",
            "-itsoffset", itsoffset,
            "-f", "yuv4mpegpipe", "-i", "pipe:0",
            "-vf", graph,
            "-fps_mode", "passthrough",
            "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1",
        ]

        let black = try ffmpegRunner.spawnTracked(
            executableURL: binary,
            arguments: commandArgs,
            pipeStdin: true,
            captureStdout: true,
            captureStderr: true
        )
        let white: ManagedChildProcess
        do {
            white = try ffmpegRunner.spawnTracked(
                executableURL: binary,
                arguments: commandArgs,
                pipeStdin: true,
                captureStdout: true,
                captureStderr: true
            )
        } catch {
            _ = black.terminateAndReap(gracePeriod: gracePeriod)
            throw error
        }

        self.blackProcess = black
        self.whiteProcess = white

        self.blackStderrTask = Task.detached(priority: .userInitiated) {
            String(decoding: black.drainStderr(), as: UTF8.self)
        }
        self.whiteStderrTask = Task.detached(priority: .userInitiated) {
            String(decoding: white.drainStderr(), as: UTF8.self)
        }

        Self.startFeeder(process: black, grayValue: 0, width: width, height: height, frameCount: frameCount)
        Self.startFeeder(process: white, grayValue: 255, width: width, height: height, frameCount: frameCount)
    }

    deinit {
        close()
    }

    /// Builds the exact `-vf` filter graph used for dual black/white libass text burning.
    public static func burnFilterGraph(scriptURL: URL, fontsDirectory: URL) -> String {
        let escapedScript = FFmpegRunner.filterEscape(scriptURL.path)
        let escapedFonts = FFmpegRunner.filterEscape(fontsDirectory.path)
        return "scale=in_range=full:in_color_matrix=bt601,format=rgb24,ass=filename=\(escapedScript):fontsdir=\(escapedFonts)"
    }

    /// Reads and converts frame `index`'s black and white burn buffers into normalized `[0.0, 1.0]` RGB floats.
    ///
    /// Each frame may be requested at most once. Frames read ahead are buffered compactly as raw
    /// `UInt8` RGB24 bytes (1/4 the memory of float32). Calling `close()` from another thread
    /// immediately unblocks any pending read via child process termination without deadlocking.
    public func frame(at index: Int) throws -> (black: [Float], white: [Float]) {
        guard index >= 0, index < frameCount else {
            throw EngineError.cardError("Burn frame index \(index) out of range 0..<\(frameCount).")
        }
        if closedFlag.withLock({ $0 }) {
            throw EngineError.cardError("CardTextBurns has already been closed.")
        }

        readerLock.lock()
        defer { readerLock.unlock() }

        if closedFlag.withLock({ $0 }) {
            throw EngineError.cardError("CardTextBurns has already been closed.")
        }

        if let cached = waiting.removeValue(forKey: index) {
            return (Self.bytesToNormalizedFloats(cached.black), Self.bytesToNormalizedFloats(cached.white))
        }

        if index < nextReadIndex {
            throw EngineError.cardError("Burn frame index \(index) was already consumed and cannot be read again.")
        }

        while nextReadIndex <= index {
            if closedFlag.withLock({ $0 }) {
                throw EngineError.cardError("CardTextBurns was closed while reading frame \(index).")
            }
            let blackRaw = try readNextBurn(from: blackProcess)
            let whiteRaw = try readNextBurn(from: whiteProcess)
            waiting[nextReadIndex] = (blackRaw, whiteRaw)
            nextReadIndex += 1
        }

        guard let pair = waiting.removeValue(forKey: index) else {
            throw EngineError.cardError("Internal burn buffer missing frame \(index).")
        }
        return (Self.bytesToNormalizedFloats(pair.black), Self.bytesToNormalizedFloats(pair.white))
    }

    /// Deterministically terminates and reaps BOTH FFmpeg burn processes without ever blocking on `readerLock`
    /// prior to child teardown (idempotent and deadlock-free under cancellation).
    public func close() {
        let shouldClose = closedFlag.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
        }
        guard shouldClose else { return }

        // Terminate child process groups FIRST (without holding readerLock): killing the children closes
        // their pipe endpoints so any blocked `readNextBurn()` in `frame(at:)` unblocks immediately with EOF.
        _ = blackProcess.terminateAndReap(gracePeriod: gracePeriod)
        _ = whiteProcess.terminateAndReap(gracePeriod: gracePeriod)
        blackProcess.closeStdout()
        whiteProcess.closeStdout()
        blackStderrTask.cancel()
        whiteStderrTask.cancel()

        // Safe to clear buffered frames now that any in-flight reader has been unblocked.
        readerLock.lock()
        waiting.removeAll(keepingCapacity: false)
        readerLock.unlock()
    }

    // MARK: - Private Helpers

    private func readNextBurn(from process: ManagedChildProcess) throws -> Data {
        let expectedBytes = width * height * 3
        let raw = process.readStdoutExactly(expectedBytes)
        if raw.count < expectedBytes {
            _ = process.waitUntilExit()
            if closedFlag.withLock({ $0 }) {
                throw EngineError.cardError("CardTextBurns was closed before burn stream finished.")
            }
            throw EngineError.cardError(
                "Drawing name card failed: libass burn stream ended early (\(raw.count)/\(expectedBytes) bytes)."
            )
        }
        return raw
    }

    private static func startFeeder(
        process: ManagedChildProcess,
        grayValue: UInt8,
        width: Int,
        height: Int,
        frameCount: Int
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let header = Data(
                "YUV4MPEG2 W\(width) H\(height) F\(Int(fps)):1 Ip A1:1 Cmono XCOLORRANGE=FULL\n".utf8
            )
            let framePrefix = Data("FRAME\n".utf8)
            var frameBytes = Data(capacity: framePrefix.count + width * height)
            frameBytes.append(framePrefix)
            frameBytes.append(Data(repeating: grayValue, count: width * height))

            defer { process.closeStdin() }
            do {
                try process.writeStdin(header)
                for _ in 0..<frameCount {
                    try process.writeStdin(frameBytes)
                }
            } catch {
                // Early termination is reported by the stdout reader.
            }
        }
    }

    private static func bytesToNormalizedFloats(_ bytes: Data) -> [Float] {
        let count = bytes.count
        var output = [Float](repeating: 0, count: count)
        let inv255: Float = 1.0 / 255.0
        bytes.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            output.withUnsafeMutableBufferPointer { dst in
                for i in 0..<count {
                    dst[i] = Float(src[i]) * inv255
                }
            }
        }
        return output
    }
}
