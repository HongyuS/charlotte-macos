// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteMedia
import CharlotteResources
import Foundation
import os
import Testing

/// Video frame processor that always throws, exercising the `v3.0.2` `encode_failed` -> `notEncoded` fallback path.
private struct FailingVideoProcessor: VideoFrameProcessing {
    func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws {
        throw EngineError.gpuProcessorUnavailable(reason: "Simulated GPU encode failure")
    }
}

@Suite("CutsceneEngine End-to-End Integration & v3.0.2 Invariants")
struct CutsceneEngineIntegrationTests {
    @Test
    func `End-to-end lossless conversion produces valid MKV and keeps source directory untouched`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_Sample"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let events = EventRecorder()
        let engine = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)

        let summary = try await engine.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, effectCards: false)
        ) { events.record($0) }

        #expect(summary.succeededFiles == ["Cs_Sample.usm"])
        #expect(summary.notEncodedFiles.isEmpty)
        #expect(summary.failureCount == 0)

        let expectedMKV = fixture.outputDir
            .appendingPathComponent("Cs_Sample", isDirectory: true)
            .appendingPathComponent("Cs_Sample.mkv", isDirectory: false)
        #expect(FileManager.default.fileExists(atPath: expectedMKV.path))

        // Intermediates (.ivf, .mkv.part) must be cleaned up.
        let ivfPath = fixture.outputDir.appendingPathComponent("Cs_Sample/Cs_Sample.ivf").path
        let partPath = fixture.outputDir.appendingPathComponent("Cs_Sample/Cs_Sample.mkv.part").path
        #expect(!FileManager.default.fileExists(atPath: ivfPath))
        #expect(!FileManager.default.fileExists(atPath: partPath))

        // Source directory must have zero scratch/index files written into it.
        let sourceEntries = try FileManager.default.contentsOfDirectory(atPath: fixture.sourceDir.path)
        #expect(sourceEntries == ["Cs_Sample.usm"])

        // Verify output MKV decodes cleanly with ffmpeg.
        let runner = FFmpegRunner()
        try await runner.runFFmpeg(
            arguments: ["-i", expectedMKV.path, "-f", "null", "-"],
            errorContext: "Verify MKV",
            ffmpegURL: ffmpegURL
        )

        #expect(events.snapshot().contains {
            if case .result(let file, _, _, let status) = $0 {
                return file == "Cs_Sample.usm" && status == .ok
            }
            return false
        })
    }

    @Test
    func `Failed re-encode falls back to lossless MKV with notEncoded status and batch summary (v3.0.2)`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_Fallback"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let events = EventRecorder()
        let engine = makeEngine(
            fixture: fixture,
            ffmpegURL: ffmpegURL,
            videoProcessor: FailingVideoProcessor()
        )

        let summary = try await engine.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, applyRestoration: true, effectCards: false)
        ) { events.record($0) }

        #expect(summary.succeededFiles.isEmpty)
        #expect(summary.notEncodedFiles == ["Cs_Fallback.usm"])
        #expect(summary.failureCount == 0)

        let outputMKV = fixture.outputDir.appendingPathComponent("Cs_Fallback/Cs_Fallback.mkv")
        #expect(FileManager.default.fileExists(atPath: outputMKV.path))

        let recorded = events.snapshot()
        let resultStatus: ResultStatus? = recorded.compactMap {
            if case .result(let file, _, _, let status) = $0, file == "Cs_Fallback.usm" {
                return status
            }
            return nil
        }.first
        #expect(resultStatus == .encodeFailed)
        #expect(resultStatus?.jobStatus == .notEncoded)

        // NDJSON serialization must carry `"status":"encode_failed"`.
        let resultEvent = try #require(recorded.first {
            if case .result = $0 { return true }
            return false
        })
        let ndjson = try resultEvent.ndjsonLine()
        #expect(ndjson.contains(#""status":"encode_failed""#))

        // Batch-end warning summary lists affected file.
        #expect(recorded.contains {
            if case .log(.warning, let msg) = $0 {
                return msg.contains("Cs_Fallback.usm")
            }
            return false
        })

        // Every stageEnd MUST be paired with a preceding stageStart (zero orphan stageEnd("ffmpeg")).
        let ffmpegStarts = recorded.filter {
            if case .stageStart(let s, _, _) = $0 { return s == "ffmpeg" }
            return false
        }.count
        let ffmpegEnds = recorded.filter {
            if case .stageEnd(let s) = $0 { return s == "ffmpeg" }
            return false
        }.count
        #expect(ffmpegStarts == ffmpegEnds)
    }

    @Test
    func `RecoveredKeysStore keys are read back by both probeAll and processAll without re-cracking`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_RecoveredOnly"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // Remove Cs_RecoveredOnly from keys.json and place it ONLY in recovered_keys.json.
        try Data(#"{"list":[]}"#.utf8).write(to: fixture.paths.keysFileURL)
        let recoveredStore = RecoveredKeysStore(paths: fixture.paths)
        try recoveredStore.add(stem: "Cs_RecoveredOnly", videoKey: 123456789)

        let events = EventRecorder()
        let engine = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)

        let probes = await engine.probeAll(usmURLs: fixture.usmURLs)
        try #require(probes.count == 1)
        #expect(probes[0].hasKey == true)

        let summary = try await engine.processAll(
            usmURLs: fixture.usmURLs,
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, effectCards: false)
        ) { events.record($0) }

        #expect(summary.succeededFiles == ["Cs_RecoveredOnly.usm"])
        // Must NOT have triggered offline cracking since recovered_keys.json supplied the key.
        #expect(!events.snapshot().contains {
            if case .crack = $0 { return true }
            return false
        })
    }

    @Test
    func `VideoToolbox encoder mode encodes real Main10 HEVC MKV with both hard-sub and Metal restoration`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_VTHardSub", "Cs_VTRestore"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let subDir = fixture.paths.subtitlesDirectory.appendingPathComponent("EN", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("1\n00:00:00,00 --> 00:00:01,00\nSub\n".utf8)
            .write(to: subDir.appendingPathComponent("Cs_VTHardSub_EN.srt"))

        // 1. Hard-sub only with native VideoToolbox Main10 (no FFmpeg hevc_videotoolbox needed!).
        let engineHardSub = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)
        let summaryHardSub = try await engineHardSub.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(
                skipExisting: false,
                hardSub: true,
                effectCards: false,
                encoderMode: .videoToolboxFast,
                crf: 18
            )
        )
        #expect(summaryHardSub.succeededFiles == ["Cs_VTHardSub.usm"])
        #expect(summaryHardSub.notEncodedFiles.isEmpty)

        let hardSubMKV = fixture.outputDir.appendingPathComponent("Cs_VTHardSub/Cs_VTHardSub.mkv")
        let runner = FFmpegRunner()
        let probeHardSub = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-i", hardSubMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probeHardSub.exitCode == 0)
        #expect(probeHardSub.stderrText.contains("hevc (Main 10)"))
        #expect(probeHardSub.stderrText.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"))

        // 2. Metal restoration + native VideoToolbox Main10.
        let gpuRunner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))
        let gpuProcessor = try CharlotteGPUVideoProcessor(ffmpegRunner: gpuRunner)
        let engineRestore = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL, videoProcessor: gpuProcessor)
        let summaryRestore = try await engineRestore.processAll(
            usmURLs: [fixture.usmURLs[1]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(
                skipExisting: false,
                applyRestoration: true,
                effectCards: false,
                encoderMode: .videoToolboxFast,
                crf: 13
            )
        )
        #expect(summaryRestore.succeededFiles == ["Cs_VTRestore.usm"])
        #expect(summaryRestore.notEncodedFiles.isEmpty)

        let restoreMKV = fixture.outputDir.appendingPathComponent("Cs_VTRestore/Cs_VTRestore.mkv")
        let probeRestore = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-i", restoreMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probeRestore.exitCode == 0)
        #expect(probeRestore.stderrText.contains("hevc (Main 10)"))
        #expect(probeRestore.stderrText.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"))

        // 3. Combined Metal restoration + hard-sub + native VideoToolbox Main10 (exercises FFmpegSubtitleFilterProcessor).
        let combinedFixture = try await makeUSMFixture(stems: ["Cs_VTBoth"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: combinedFixture.root) }
        let combinedSubDir = combinedFixture.paths.subtitlesDirectory.appendingPathComponent("EN", isDirectory: true)
        try FileManager.default.createDirectory(at: combinedSubDir, withIntermediateDirectories: true)
        try Data("1\n00:00:00,00 --> 00:00:01,00\nCombined Sub\n".utf8)
            .write(to: combinedSubDir.appendingPathComponent("Cs_VTBoth_EN.srt"))

        let engineBoth = makeEngine(fixture: combinedFixture, ffmpegURL: ffmpegURL, videoProcessor: gpuProcessor)
        let summaryBoth = try await engineBoth.processAll(
            usmURLs: [combinedFixture.usmURLs[0]],
            outputDirectory: combinedFixture.outputDir,
            options: RunOptions(
                skipExisting: false,
                applyRestoration: true,
                hardSub: true,
                effectCards: false,
                encoderMode: .videoToolboxFast,
                crf: 15
            )
        )
        #expect(summaryBoth.succeededFiles == ["Cs_VTBoth.usm"])
        #expect(summaryBoth.notEncodedFiles.isEmpty)

        let bothMKV = combinedFixture.outputDir.appendingPathComponent("Cs_VTBoth/Cs_VTBoth.mkv")
        let probeBoth = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-i", bothMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probeBoth.exitCode == 0)
        #expect(probeBoth.stderrText.contains("hevc (Main 10)"))
        #expect(probeBoth.stderrText.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"))
    }

    @Test
    func `ArtCNNModelLocator respects priority order and locates repo model weights`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-model-locator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeModel(_ rel: String) throws -> URL {
            let url = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("onnx".utf8).write(to: url)
            return url
        }

        let envModel = try makeModel("env/ArtCNN_R8F64.onnx")
        let bundleModel = try makeModel("App.app/Contents/Resources/Models/ArtCNN_R8F64.onnx")
        let helperModel = try makeModel("HelperApp.app/Contents/Resources/Models/ArtCNN_R8F64.onnx")
        let repoModel = try makeModel("repo/App/Resources/Models/ArtCNN_R8F64.onnx")

        let l1 = ArtCNNModelLocator(
            environment: ["CHARLOTTE_MODEL_PATH": envModel.path],
            bundleResourceURL: bundleModel.deletingLastPathComponent().deletingLastPathComponent(),
            executableURL: helperModel.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Helpers/charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l1.locate() == envModel.standardizedFileURL)

        let l2 = ArtCNNModelLocator(
            environment: [:],
            bundleResourceURL: bundleModel.deletingLastPathComponent().deletingLastPathComponent(),
            executableURL: helperModel.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Helpers/charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l2.locate() == bundleModel.standardizedFileURL)

        let l3 = ArtCNNModelLocator(
            environment: [:],
            bundleResourceURL: nil,
            executableURL: helperModel.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Helpers/charlotte-cli"),
            workingDirectoryURL: dir.appendingPathComponent("repo")
        )
        #expect(l3.locate() == helperModel.standardizedFileURL)

        let l4 = ArtCNNModelLocator(
            environment: [:],
            bundleResourceURL: nil,
            executableURL: nil,
            workingDirectoryURL: dir.appendingPathComponent("repo/Packages/CharlotteEngine")
        )
        #expect(l4.locate() == repoModel.standardizedFileURL)

        // Verify live workspace App/Resources/Models/ArtCNN_R8F64.onnx discovery when present.
        let workspaceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let workspaceModel = workspaceRoot.appendingPathComponent("App/Resources/Models/ArtCNN_R8F64.onnx")
        if FileManager.default.fileExists(atPath: workspaceModel.path) {
            let liveLocator = ArtCNNModelLocator(
                environment: [:],
                bundleResourceURL: nil,
                executableURL: nil,
                workingDirectoryURL: workspaceRoot.appendingPathComponent("Packages/CharlotteEngine")
            )
            #expect(liveLocator.locate() == workspaceModel.standardizedFileURL)
        }
    }

    @Test
    func `CutsceneEngine with CharlotteGPUVideoProcessor executes real Metal restoration into 10-bit HEVC MKV`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_MetalRestore"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))
        let gpuProcessor = try CharlotteGPUVideoProcessor(ffmpegRunner: runner)
        let events = EventRecorder()
        let engine = makeEngine(
            fixture: fixture,
            ffmpegURL: ffmpegURL,
            videoProcessor: gpuProcessor
        )

        let summary = try await engine.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(
                skipExisting: false,
                applyRestoration: true,
                effectCards: false,
                crf: 28,
                preset: .ultrafast,
                x265Params: ""
            )
        ) { events.record($0) }

        #expect(summary.succeededFiles == ["Cs_MetalRestore.usm"])
        #expect(summary.notEncodedFiles.isEmpty)
        #expect(summary.failureCount == 0)

        let outputMKV = fixture.outputDir.appendingPathComponent("Cs_MetalRestore/Cs_MetalRestore.mkv")
        #expect(FileManager.default.fileExists(atPath: outputMKV.path))

        // Verify the resulting 10-bit HEVC MKV decodes cleanly with FFmpeg.
        try await runner.runFFmpeg(
            arguments: ["-i", outputMKV.path, "-f", "null", "-"],
            errorContext: "Verify Metal-restored 10-bit HEVC MKV",
            ffmpegURL: ffmpegURL
        )

        let recorded = events.snapshot()
        #expect(recorded.contains {
            if case .result(let file, _, _, let status) = $0 {
                return file == "Cs_MetalRestore.usm" && status == .ok
            }
            return false
        })
        let ffmpegStarts = recorded.filter {
            if case .stageStart(let s, _, _) = $0 { return s == "ffmpeg" }
            return false
        }.count
        let ffmpegEnds = recorded.filter {
            if case .stageEnd(let s) = $0 { return s == "ffmpeg" }
            return false
        }.count
        #expect(ffmpegStarts == 1 && ffmpegEnds == 1)
    }

    @Test
    func `Failed final rename preserves completed mkv.part while cleaning up other intermediates (v3.0.2)`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_RenameFail"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))
        let failingMuxer = MatroskaMuxer(ffmpegRunner: runner) { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [
                NSLocalizedDescriptionKey: "Target file is locked",
            ])
        }

        let events = EventRecorder()
        let engine = makeEngine(
            fixture: fixture,
            ffmpegURL: ffmpegURL,
            matroskaMuxer: failingMuxer
        )

        let summary = try await engine.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, effectCards: false)
        ) { events.record($0) }

        #expect(summary.failureCount == 1)

        // Completed `.mkv.part` MUST still exist and be a valid MKV!
        let partURL = fixture.outputDir.appendingPathComponent("Cs_RenameFail/Cs_RenameFail.mkv.part")
        #expect(FileManager.default.fileExists(atPath: partURL.path))
        try await runner.runFFmpeg(
            arguments: ["-i", partURL.path, "-f", "null", "-"],
            errorContext: "Verify preserved .mkv.part",
            ffmpegURL: ffmpegURL
        )

        // Meanwhile, other intermediates (.ivf) MUST have been cleaned up!
        let ivfURL = fixture.outputDir.appendingPathComponent("Cs_RenameFail/Cs_RenameFail.ivf")
        #expect(!FileManager.default.fileExists(atPath: ivfURL.path))

        // Error event carries preserved .mkv.part path.
        #expect(events.snapshot().contains {
            if case .error(let file, let msg) = $0 {
                return file == "Cs_RenameFail.usm" && msg.contains(".mkv.part")
            }
            return false
        })
    }

    @Test
    func `Skip targets only the named file while cancel takes precedence over skip`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_One", "Cs_Two"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // 1. Pre-queued skip for Cs_One skips Cs_One and STILL completes Cs_Two.
        let eventsSkip = EventRecorder()
        let engineSkip = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)
        let summarySkip = try await engineSkip.processAll(
            usmURLs: fixture.usmURLs,
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, effectCards: false)
        ) { event in
            eventsSkip.record(event)
            if case .jobStart(let file, _) = event, file == "Cs_One.usm" {
                engineSkip.skip(fileName: "Cs_One.usm")
            }
        }

        #expect(summarySkip.skippedFiles == ["Cs_One.usm"])
        #expect(summarySkip.succeededFiles == ["Cs_Two.usm"])
        #expect(summarySkip.cancelledAtFile == nil)
        #expect(eventsSkip.snapshot().contains(.jobSkipped(file: "Cs_One.usm", reason: .requested)))

        // 2. When both skip and cancel fire on Cs_One, cancel wins and stops before Cs_Two.
        let eventsCancel = EventRecorder()
        let engineCancel = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)
        let summaryCancel = try await engineCancel.processAll(
            usmURLs: fixture.usmURLs,
            outputDirectory: fixture.outputDir,
            options: RunOptions(skipExisting: false, effectCards: false)
        ) { event in
            eventsCancel.record(event)
            if case .jobStart(let file, _) = event, file == "Cs_One.usm" {
                engineCancel.skip(fileName: "Cs_One.usm")
                engineCancel.cancel()
            }
        }

        #expect(summaryCancel.cancelledAtFile == "Cs_One.usm")
        #expect(summaryCancel.succeededFiles.isEmpty)
        #expect(eventsCancel.snapshot().contains(.cancelled(file: "Cs_One.usm")))
    }

    @Test
    func `probeAll reports key presence, version, subtitles, and cipher generation accurately`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_Probe"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // Place a local EN subtitle for Cs_Probe.
        let subDir = fixture.paths.subtitlesDirectory.appendingPathComponent("EN", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("1\n00:00:00,00 --> 00:00:01,00\nHello\n".utf8)
            .write(to: subDir.appendingPathComponent("Cs_Probe_EN.srt"))

        let events = EventRecorder()
        let engine = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)
        let probes = await engine.probeAll(usmURLs: fixture.usmURLs) { events.record($0) }

        try #require(probes.count == 1)
        #expect(probes[0].file == "Cs_Probe.usm")
        #expect(probes[0].hasKey == true)
        #expect(probes[0].version == "5.0")
        #expect(probes[0].subtitles == ["EN"])
        #expect(probes[0].streamCipher == false)
    }

    @Test
    func `Hard-sub re-encode executes real CoreText libass and 10-bit libx265 into valid MKV`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let fixture = try await makeUSMFixture(stems: ["Cs_HardSub"], ffmpegURL: ffmpegURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let subDir = fixture.paths.subtitlesDirectory.appendingPathComponent("EN", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("1\n00:00:00,00 --> 00:00:01,00\nBurned Subtitle\n".utf8)
            .write(to: subDir.appendingPathComponent("Cs_HardSub_EN.srt"))

        let events = EventRecorder()
        let engine = makeEngine(fixture: fixture, ffmpegURL: ffmpegURL)
        let summary = try await engine.processAll(
            usmURLs: [fixture.usmURLs[0]],
            outputDirectory: fixture.outputDir,
            options: RunOptions(
                skipExisting: false,
                hardSub: true,
                effectCards: false,
                crf: 28,
                preset: .ultrafast,
                x265Params: ""
            )
        ) { events.record($0) }

        #expect(summary.succeededFiles == ["Cs_HardSub.usm"])
        #expect(summary.notEncodedFiles.isEmpty)
        #expect(summary.failureCount == 0)

        let outputMKV = fixture.outputDir.appendingPathComponent("Cs_HardSub/Cs_HardSub.mkv")
        #expect(FileManager.default.fileExists(atPath: outputMKV.path))

        let runner = FFmpegRunner()
        try await runner.runFFmpeg(
            arguments: ["-i", outputMKV.path, "-f", "null", "-"],
            errorContext: "Verify 10-bit HEVC hard-sub MKV",
            ffmpegURL: ffmpegURL
        )
    }

    // MARK: - Synthetic Fixture Builders (Zero Copyrighted Game Assets)

    private struct USMFixture {
        let root: URL
        let paths: CharlottePaths
        let sourceDir: URL
        let outputDir: URL
        let usmURLs: [URL]
    }

    private func makeEngine(
        fixture: USMFixture,
        ffmpegURL: URL,
        videoProcessor: (any VideoFrameProcessing)? = nil,
        matroskaMuxer: MatroskaMuxer? = nil
    ) -> CutsceneEngine {
        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))
        return CutsceneEngine(
            paths: fixture.paths,
            keysDatabase: KeysDatabase(paths: fixture.paths),
            ffmpegRunner: runner,
            fontSubsetter: PassthroughFontSubsetter(),
            videoProcessor: videoProcessor,
            matroskaMuxer: matroskaMuxer,
            overrideFonts: [],
            autoSyncSubtitles: false
        )
    }

    private func makeUSMFixture(stems: [String], ffmpegURL: URL) async throws -> USMFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-engine-int-\(UUID().uuidString)", isDirectory: true)
        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let outputDir = root.appendingPathComponent("output", isDirectory: true)
        for d in [dataDir, cacheDir, sourceDir, outputDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let paths = CharlottePaths(dataDirectory: dataDir, cacheDirectory: cacheDir)
        let videoKey: UInt64 = 123456789

        // Create keys.json for our synthetic stems.
        let stemsJSON = stems.map { "\"\($0)\"" }.joined(separator: ",")
        let keysJSON = """
        {
          "list": [
            {
              "version": "5.0",
              "videoKey": \(videoKey),
              "videos": [\(stemsJSON)]
            }
          ]
        }
        """
        try Data(keysJSON.utf8).write(to: paths.keysFileURL)

        // Generate a tiny 2-frame 64x64 VP9 IVF via ffmpeg.
        let ivfURL = root.appendingPathComponent("synth.ivf")
        let y4mURL = root.appendingPathComponent("synth.y4m")
        let frameData = Data("FRAME\n".utf8) + Data(repeating: 0x40, count: 64 * 64 * 3 / 2)
        let y4mData = Data("YUV4MPEG2 W64 H64 F30:1 Ip A1:1 C420\n".utf8) + frameData + frameData
        try y4mData.write(to: y4mURL)

        let runner = FFmpegRunner()
        try await runner.runFFmpeg(
            arguments: [
                "-f", "yuv4mpegpipe", "-i", y4mURL.path,
                "-c:v", "libvpx-vp9", "-b:v", "100k",
                "-f", "ivf", ivfURL.path,
            ],
            errorContext: "Generate synthetic VP9 IVF",
            ffmpegURL: ffmpegURL
        )
        let plainIVF = try Data(contentsOf: ivfURL)

        var usmURLs: [URL] = []
        for stem in stems {
            let key = DecryptionKey.legacyKey(videoKey: videoKey, stem: stem)
            let usmBytes = buildSyntheticLegacyUSM(ivfPayload: plainIVF, key: key)
            let usmURL = sourceDir.appendingPathComponent("\(stem).usm")
            try usmBytes.write(to: usmURL)
            usmURLs.append(usmURL)
        }

        return USMFixture(
            root: root,
            paths: paths,
            sourceDir: sourceDir,
            outputDir: outputDir,
            usmURLs: usmURLs
        )
    }

    /// Builds a minimal valid pre-7.1 `.usm` file containing a single encrypted `@SFV` data chunk.
    private func buildSyntheticLegacyUSM(ivfPayload: Data, key: DecryptionKey) -> Data {
        var encrypted = Array(ivfPayload)
        if USMFormat.isMasked(payloadSize: encrypted.count) {
            // Apply the forward legacy CRIWARE video mask (exact inverse of USMVideoCipher.decryptLegacyVideo).
            let mask1 = USMVideoCipher.buildMask(for: key.combined)
            let mask2 = mask1.map { $0 ^ 0xFF }
            var activeMask2 = mask2
            let bodyStart = USMFormat.cipherStart
            var i = bodyStart
            while i < encrypted.count {
                let plain = encrypted[i]
                let cipher = plain ^ activeMask2[i & 0x1F]
                encrypted[i] = cipher
                activeMask2[i & 0x1F] = plain ^ mask2[i & 0x1F]
                i += 1
            }
            for j in USMFormat.maskStart..<USMFormat.cipherStart {
                encrypted[j] ^= mask1[j & 0x1F] ^ encrypted[0x100 + j]
            }
        }

        // Minimal @SFV header chunk (dataType = 1, empty @UTF table without nonce) + @SFV data chunk (dataType = 0).
        var out = Data()
        let utfHeader = buildMinimalUTFWithoutNonce()
        out.append(buildUSMChunk(signature: "@SFV", dataType: 1, payload: utfHeader))
        out.append(buildUSMChunk(signature: "@SFV", dataType: 0, payload: Data(encrypted)))
        return out
    }

    private func buildMinimalUTFWithoutNonce() -> Data {
        // 8-byte "@UTF" + tableSize(24), zero columns -> UTFTableReader returns [:] (nonce == nil).
        var data = Data("@UTF".utf8)
        appendUInt32BE(&data, 24)
        appendUInt16BE(&data, 0)  // magic/unknown
        appendUInt16BE(&data, 24) // rowsOffset
        appendUInt32BE(&data, 24) // stringsOffset
        appendUInt32BE(&data, 24) // dataOffset
        appendUInt32BE(&data, 0)  // tableNameOffset
        appendUInt16BE(&data, 0)  // columnCount = 0
        appendUInt16BE(&data, 0)  // rowLength
        appendUInt32BE(&data, 0)  // rowCount
        return data
    }

    private func buildUSMChunk(signature: String, dataType: UInt8, payload: Data) -> Data {
        var chunk = Data(capacity: 32 + payload.count)
        chunk.append(contentsOf: signature.utf8)
        appendUInt32BE(&chunk, UInt32(0x18 + payload.count))
        chunk.append(0)    // reserved
        chunk.append(0x18) // dataOffset
        appendUInt16BE(&chunk, 0) // paddingSize
        chunk.append(0)    // channelNumber
        chunk.append(0)    // reserved
        chunk.append(0)    // reserved
        chunk.append(dataType)
        appendUInt32BE(&chunk, 0) // frameTime
        chunk.append(contentsOf: [UInt8](repeating: 0, count: 12))
        chunk.append(payload)
        return chunk
    }

    private func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func requireLocalFFmpeg() throws -> URL {
        let repoTools = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: repoTools.path) {
            return repoTools
        }
        return try FFmpegLocator().requireFFmpeg()
    }
}

private final class EventRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock<[EngineEvent]>(initialState: [])

    func record(_ event: EngineEvent) {
        lock.withLock { $0.append(event) }
    }

    func snapshot() -> [EngineEvent] {
        lock.withLock { $0 }
    }
}
