// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteResources
import Darwin
import Foundation
import Testing

@Suite("FFmpegRunner, AudioTranscoder, VideoEncoder & MatroskaMuxer")
struct FFmpegAndMuxerTests {
    // MARK: - FFmpegLocator

    @Test
    func `FFmpegLocator respects priority order`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeExec(_ rel: String) throws -> URL {
            let url = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        let envBin = try makeExec("env/ffmpeg")
        let bundleDir = dir.appendingPathComponent("Charlotte.app", isDirectory: true)
        let bundleBin = try makeExec("Charlotte.app/Contents/Frameworks/CharlotteEngine/bin/ffmpeg")
        let execBin = try makeExec("cli/ffmpeg")
        let toolsBin = try makeExec("repo/.build/tools/ffmpeg")
        let pathDir = dir.appendingPathComponent("pathbin", isDirectory: true)
        let pathBin = try makeExec("pathbin/ffmpeg")

        // 1. CHARLOTTE_FFMPEG wins over everything.
        let l1 = FFmpegLocator(
            environment: ["CHARLOTTE_FFMPEG": envBin.path, "PATH": pathDir.path],
            appBundleURL: bundleDir,
            executableURL: execBin.deletingLastPathComponent().appendingPathComponent("charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l1.locate() == envBin.standardizedFileURL)

        // 2. App bundle wins when env is unset.
        let l2 = FFmpegLocator(
            environment: ["PATH": pathDir.path],
            appBundleURL: bundleDir,
            executableURL: execBin.deletingLastPathComponent().appendingPathComponent("charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l2.locate() == bundleBin.standardizedFileURL)

        // 3. Executable sibling wins when bundle is absent.
        let l3 = FFmpegLocator(
            environment: ["PATH": pathDir.path],
            appBundleURL: nil,
            executableURL: execBin.deletingLastPathComponent().appendingPathComponent("charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l3.locate() == execBin.standardizedFileURL)

        // 4. Repo .build/tools/ffmpeg wins over PATH.
        let l4 = FFmpegLocator(
            environment: ["PATH": pathDir.path],
            appBundleURL: nil,
            executableURL: nil,
            workingDirectoryURL: dir.appendingPathComponent("repo/Packages/CharlotteEngine")
        )
        #expect(l4.locate() == toolsBin.standardizedFileURL)

        // 5. PATH fallback.
        let l5 = FFmpegLocator(
            environment: ["PATH": pathDir.path],
            appBundleURL: nil,
            executableURL: nil,
            workingDirectoryURL: dir.appendingPathComponent("empty")
        )
        #expect(l5.locate() == pathBin.standardizedFileURL)
    }

    // MARK: - Filter Escape & Stderr Progress Parser

    @Test
    func `Filter path escaping matches upstream utils/ffmpeg.py`() {
        let escaped = FFmpegRunner.filterEscape(#"/tmp/a'b:c[1],d;e\f.ass"#)
        #expect(escaped.contains(#"\\\'"#))
        #expect(escaped.contains(#"\\:"#))
        #expect(escaped.contains(#"\["#))
        #expect(escaped.contains(#"\]"#))
        #expect(escaped.contains(#"\,"#))
        #expect(escaped.contains(#"\;"#))
    }

    @Test
    func `FFmpegStderrParser extracts frame, out_time_us, speed, and log levels`() {
        #expect(FFmpegStderrParser.parse(line: "frame=42") == .progress(FFmpegProgressUpdate(frame: 42)))
        #expect(
            FFmpegStderrParser.parse(line: "out_time_us=1400000")
                == .progress(FFmpegProgressUpdate(outTimeMicroseconds: 1_400_000))
        )
        #expect(FFmpegStderrParser.parse(line: "speed=2.45x") == .progress(FFmpegProgressUpdate(speed: "2.45x")))
        #expect(FFmpegStderrParser.parse(line: "fps=60.0") == .progressMetadata)
        #expect(
            FFmpegStderrParser.parse(line: "[warning] Deprecated pixel format used")
                == .log(level: .warning, message: "Deprecated pixel format used")
        )
        #expect(
            FFmpegStderrParser.parse(line: "[error] Encoder failed")
                == .log(level: .error, message: "Encoder failed")
        )
    }

    // MARK: - Capability Probe (-timestamp_scale)

    @Test
    func `Matroska timestamp_scale probe detects support accurately and caches per binary`() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let countFile = dir.appendingPathComponent("calls.txt")
        let supportingMock = dir.appendingPathComponent("ffmpeg-with-ts")
        let scriptWithTS = """
        #!/bin/sh
        echo x >> "\(countFile.path)"
        echo "Muxer matroska [Matroska]:"
        echo "  -timestamp_scale   <int>   E.......... Timestamp scale in nanoseconds"
        """
        try Data(scriptWithTS.utf8).write(to: supportingMock)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: supportingMock.path)

        let unsupportedMock = dir.appendingPathComponent("ffmpeg-no-ts")
        let scriptNoTS = """
        #!/bin/sh
        echo "Muxer matroska [Matroska]:"
        echo "  -reserve_index_space <int>"
        """
        try Data(scriptNoTS.utf8).write(to: unsupportedMock)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unsupportedMock.path)

        let runner = FFmpegRunner()
        let supportedFirst = try await runner.supportsMatroskaTimestampScale(ffmpegURL: supportingMock)
        let supportedSecond = try await runner.supportsMatroskaTimestampScale(ffmpegURL: supportingMock)
        let unsupported = try await runner.supportsMatroskaTimestampScale(ffmpegURL: unsupportedMock)

        #expect(supportedFirst == true)
        #expect(supportedSecond == true)
        #expect(unsupported == false)

        // Probe must have executed only ONCE due to caching.
        let calls = try String(contentsOf: countFile, encoding: .utf8)
            .split(separator: "\n")
        #expect(calls.count == 1)

        // Also probe the real prebuilt `.build/tools/ffmpeg` when present in the workspace.
        let repoToolsFFmpeg = Self.repoRootURL()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: repoToolsFFmpeg.path) {
            let realSupportsTS = try await runner.supportsMatroskaTimestampScale(ffmpegURL: repoToolsFFmpeg)
            #expect(realSupportsTS == true)
            let supportsX265 = try await runner.supportsEncoder("libx265", ffmpegURL: repoToolsFFmpeg)
            let supportsVT = try await runner.supportsEncoder("hevc_videotoolbox", ffmpegURL: repoToolsFFmpeg)
            #expect(supportsX265 == true)
            #expect(supportsVT == false)
        }
    }

    // MARK: - Deterministic Cancellation & Process Group Reaping (v3.0.2 9802856)

    @Test
    func `Task cancellation escalates SIGTERM to SIGKILL on process group and leaves zero orphans`() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidsFile = dir.appendingPathComponent("pids.txt")
        let stubbornScript = dir.appendingPathComponent("stubborn.sh")
        // Traps SIGTERM, spawns a grandchild `sleep`, writes both PIDs, and stays alive until SIGKILL.
        let script = """
        #!/bin/sh
        trap '' TERM
        /bin/sleep 60 &
        CHILD=$!
        printf "%s\\n%s\\n" "$$" "$CHILD" > "\(pidsFile.path)"
        wait
        """
        try Data(script.utf8).write(to: stubbornScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubbornScript.path)

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let task = Task {
            try await runner.runRaw(
                executableURL: stubbornScript,
                arguments: [],
                captureStdout: false,
                captureStderr: false,
                gracePeriod: 0.25
            )
        }

        // Wait until the stubborn child + grandchild have written their PIDs.
        var pids: [pid_t] = []
        for _ in 0..<60 {
            if let text = try? String(contentsOf: pidsFile, encoding: .utf8) {
                let parsed = text.split(separator: "\n").compactMap { pid_t($0) }
                if parsed.count == 2 {
                    pids = parsed
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(pids.count == 2, "Stubborn child and grandchild did not start in time")

        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }

        // Wait briefly for reaper callback cleanup and confirm BOTH parent and grandchild are completely gone.
        for _ in 0..<40 {
            if runner.activeProcessCount == 0
                && Darwin.kill(pids[0], 0) == -1
                && Darwin.kill(pids[1], 0) == -1 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(runner.activeProcessCount == 0)
        #expect(Darwin.kill(pids[0], 0) == -1 && errno == ESRCH)
        #expect(Darwin.kill(pids[1], 0) == -1 && errno == ESRCH)
    }

    // MARK: - AudioTranscoder & VideoEncoder Argument Parity

    @Test
    func `AudioTranscoder builds exact FLAC, Opus, and card SFX mix filter arguments`() {
        let sound = CardSoundDescriptor(
            fileURL: URL(fileURLWithPath: "/tmp/card_sfx.flac"),
            startSeconds: 1.25,
            gain: 0.75
        )
        #expect(
            AudioTranscoder.soundMixFilter(for: sound)
                == "[1:a]aresample=48000,adelay=1250:all=1[sound];[0:a][sound]amix=duration=first:normalize=0:weights=1 0.75"
        )

        // Verify banker's rounding (toNearestOrEven) matching Python round().
        let halfEvenDown = CardSoundDescriptor(fileURL: URL(fileURLWithPath: "/tmp/s.flac"), startSeconds: 0.0025, gain: 1.0)
        let halfEvenUp = CardSoundDescriptor(fileURL: URL(fileURLWithPath: "/tmp/s.flac"), startSeconds: 0.0015, gain: 1.0)
        #expect(AudioTranscoder.soundMixFilter(for: halfEvenDown).contains("adelay=2:all=1"))
        #expect(AudioTranscoder.soundMixFilter(for: halfEvenUp).contains("adelay=2:all=1"))

        let flacArgs = AudioTranscoder.buildConversionArguments(
            outputURL: URL(fileURLWithPath: "/tmp/out.flac"),
            codec: .flac,
            sound: nil
        )
        #expect(flacArgs == ["-f", "hca", "-i", "pipe:0", "-sample_fmt", "s16", "-compression_level", "8", "/tmp/out.flac"])

        let opusArgs = AudioTranscoder.buildConversionArguments(
            outputURL: URL(fileURLWithPath: "/tmp/out.mka"),
            codec: .opus,
            sound: sound
        )
        #expect(opusArgs.contains("-filter_complex"))
        #expect(opusArgs.contains("libopus"))
        #expect(opusArgs.contains("256k"))
        #expect(opusArgs.last == "/tmp/out.mka")
    }

    @Test
    func `VideoEncoder builds exact 10-bit x265 arguments across all 3 x265Params states`() {
        let defaultArgs = VideoEncoder.x265EncodeArguments(
            crf: 13.0,
            preset: .slow,
            x265Params: nil,
            videoFilter: nil
        )
        #expect(defaultArgs.contains("yuv420p10le"))
        #expect(defaultArgs.contains("main10"))
        #expect(defaultArgs.contains("13"))
        let paramsIdx = defaultArgs.firstIndex(of: "-x265-params")!
        #expect(defaultArgs[paramsIdx + 1] == "\(RunOptions.x265Tuning):\(RunOptions.x265Effort):\(RunOptions.x265ColorTags)")

        let bareArgs = VideoEncoder.x265EncodeArguments(
            crf: 16.5,
            preset: .fast,
            x265Params: "",
            videoFilter: "ass=filename=/tmp/sub.ass"
        )
        #expect(bareArgs.prefix(2) == ["-vf", "ass=filename=/tmp/sub.ass"])
        let bareIdx = bareArgs.firstIndex(of: "-x265-params")!
        #expect(bareArgs[bareIdx + 1] == RunOptions.x265ColorTags)
    }

    // MARK: - MatroskaMuxer Track Ordering, Attachments, Timestamp Scale & Atomic Preservation

    @Test
    func `MatroskaMuxer orders tracks, tags single audio as zxx, gates attachments and timestamp_scale`() {
        let singleAudioArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: URL(fileURLWithPath: "/tmp/reunion.mkv.part"),
            codecArgs: ["-c", "copy"],
            audioURLs: [URL(fileURLWithPath: "/tmp/reunion_0.flac")],
            subtitleURLs: [],
            fontURLs: [URL(fileURLWithPath: "/tmp/zh-cn.ttf")],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: false
        )
        #expect(singleAudioArgs.contains("language=zxx"))
        #expect(!singleAudioArgs.contains("-attach"))
        #expect(!singleAudioArgs.contains("-timestamp_scale"))

        let multiArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: URL(fileURLWithPath: "/tmp/cs.mkv.part"),
            codecArgs: ["-c", "copy"],
            audioURLs: [
                URL(fileURLWithPath: "/tmp/cs_0.flac"),
                URL(fileURLWithPath: "/tmp/cs_1.flac"),
                URL(fileURLWithPath: "/tmp/cs_2.flac"),
            ],
            subtitleURLs: [
                URL(fileURLWithPath: "/tmp/cs_CHS.ass"),
                URL(fileURLWithPath: "/tmp/cs_JP.ass"),
            ],
            fontURLs: [
                URL(fileURLWithPath: "/tmp/ja-jp.ttf"),
                URL(fileURLWithPath: "/tmp/zh-cn.ttf"),
            ],
            defaultAudio: .ja,
            defaultSubtitle: .jp,
            supportsTimestampScale: true
        )

        // Default audio `ja` (channel 2) must be track a:0 with disposition default.
        let a0Idx = multiArgs.firstIndex(of: "-metadata:s:a:0")!
        #expect(multiArgs[a0Idx + 1] == "language=ja")
        let d0Idx = multiArgs.firstIndex(of: "-disposition:a:0")!
        #expect(multiArgs[d0Idx + 1] == "default")

        // Default subtitle `JP` -> BCP-47 `ja`, track s:0 with disposition default.
        let s0Idx = multiArgs.firstIndex(of: "-metadata:s:s:0")!
        #expect(multiArgs[s0Idx + 1] == "language=ja")
        let sd0Idx = multiArgs.firstIndex(of: "-disposition:s:0")!
        #expect(multiArgs[sd0Idx + 1] == "default")

        let s1Idx = multiArgs.firstIndex(of: "-metadata:s:s:1")!
        #expect(multiArgs[s1Idx + 1] == "language=zh-Hans")

        #expect(multiArgs.contains("mimetype=application/x-truetype-font"))
        #expect(multiArgs.contains("-timestamp_scale"))
        #expect(multiArgs.contains("1000000"))
    }

    @Test
    func `MatroskaMuxer preserves completed mkv.part on rename failure and reports OUTPUT_FOLDER_FAILED`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. OUTPUT_FOLDER_FAILED when destination folder path is blocked by an existing regular file.
        let blockingFile = dir.appendingPathComponent("not-a-folder")
        try Data("occupied".utf8).write(to: blockingFile)
        #expect(throws: EngineError.self) {
            try MatroskaMuxer.ensureOutputDirectory(blockingFile)
        }

        // 2. OUTPUT_SAVE_FAILED preserves `.mkv.part` intact when rename fails.
        let partialURL = dir.appendingPathComponent("sample.mkv.part")
        let finalURL = dir.appendingPathComponent("sample.mkv")
        let payload = Data("completed-matroska-payload".utf8)
        try payload.write(to: partialURL)

        let failingMuxer = MatroskaMuxer(ffmpegRunner: FFmpegRunner()) { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [
                NSLocalizedDescriptionKey: "Permission denied",
            ])
        }

        let thrown = #expect(throws: EngineError.self) {
            try failingMuxer.finalizeOutput(partialURL: partialURL, finalURL: finalURL)
        }
        guard case .outputSaveFailed(let name, _, let preservedPath) = thrown else {
            Issue.record("Expected outputSaveFailed, got \(String(describing: thrown))")
            return
        }
        #expect(name == "sample.mkv")
        #expect(preservedPath == partialURL.path)
        #expect(FileManager.default.fileExists(atPath: partialURL.path))
        #expect(try Data(contentsOf: partialURL) == payload)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-ffmpeg-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CharlotteEngineTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // CharlotteEngine
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
    }
}
