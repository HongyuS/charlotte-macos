// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteResources
import Foundation
import Testing

@Suite("charlotte-cli Argument Parsing & Executable Smoke Tests")
struct CLIArgumentsTests {
    @Test
    func `Version flag selects version mode and matches 3.0.2 banner`() throws {
        let config = try CLIArgumentParser.parse(arguments: ["--version"], resolveInputsOnDisk: false)
        #expect(config.mode == .version)
        #expect(CharlotteVersion.banner == "Charlotte 3.0.2.")

        let shortConfig = try CLIArgumentParser.parse(arguments: ["-v"], resolveInputsOnDisk: false)
        #expect(shortConfig.mode == .version)
    }

    @Test
    func `Parses all long flags and short aliases accurately`() throws {
        let config = try CLIArgumentParser.parse(
            arguments: [
                "-o", "/tmp/out",
                "-f",
                "-se",
                "-nc",
                "-ac", "OPUS",
                "-da", "EN",
                "-ds", "jp",
                "-vs",
                "-hs",
                "-ec",
                "-up", "2160",
                "--upscale-model", "R16F96",
                "--chroma-upscale", "artcnn",
                "-crf", "16.5",
                "-preset", "Slower",
                "-x265", "rd=6:aq-mode=3",
                "--upscale-precision", "fp16",
                "--encoder-mode", "videotoolbox",
                "--json",
                "--lang", "zh-CN",
                "sample.usm",
            ],
            resolveInputsOnDisk: false
        )

        #expect(config.mode == .process)
        #expect(config.outputDirectory.path == "/tmp/out")
        #expect(config.jsonOutput)
        #expect(config.languageOverride == "zh-CN")
        #expect(config.options.flatOutput)
        #expect(config.options.skipExisting)
        #expect(config.options.keepIntermediates)
        #expect(config.options.audioCodec == .opus)
        #expect(config.options.defaultAudio == .en)
        #expect(config.options.defaultSubtitle == .jp)
        #expect(config.options.applyRestoration)
        #expect(config.options.hardSub)
        #expect(config.options.effectCards)
        #expect(config.options.upscaleHeight == 2160)
        #expect(config.options.upscaleModel == .r16f96)
        #expect(config.options.chromaUpscaleMode == .artcnnR8F64Chroma)
        #expect(config.options.upscalePrecision == .fp16)
        #expect(config.options.encoderMode == .videoToolboxFast)
        #expect(config.options.crf == 16.5)
        #expect(config.options.preset == .slower)
        #expect(config.options.x265Params == "rd=6:aq-mode=3")
    }

    @Test
    func `Empty x265-params string is preserved distinct from nil`() throws {
        let empty = try CLIArgumentParser.parse(
            arguments: ["--x265-params", "", "sample.usm"],
            resolveInputsOnDisk: false
        )
        #expect(empty.options.x265Params == "")

        let omitted = try CLIArgumentParser.parse(
            arguments: ["sample.usm"],
            resolveInputsOnDisk: false
        )
        #expect(omitted.options.x265Params == nil)
    }

    @Test
    func `Conflicting flags and invalid choices fail with structured parse errors`() {
        #expect(throws: CLIParseError.conflictingFlags(flag: "--crack", other: "--probe")) {
            _ = try CLIArgumentParser.parse(arguments: ["--crack", "--probe", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.conflictingFlags(flag: "--crack", other: "--key")) {
            _ = try CLIArgumentParser.parse(arguments: ["--crack", "--key", "123", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.conflictingFlags(flag: "--probe", other: "--key")) {
            _ = try CLIArgumentParser.parse(arguments: ["--probe", "--key", "123", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.keyWithMultipleFiles) {
            _ = try CLIArgumentParser.parse(arguments: ["--key", "123", "a.usm", "b.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.self) {
            _ = try CLIArgumentParser.parse(arguments: ["--crf", "99", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.self) {
            _ = try CLIArgumentParser.parse(arguments: ["--upscale", "720", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.self) {
            _ = try CLIArgumentParser.parse(arguments: ["--upscale-model", "r32f128", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.self) {
            _ = try CLIArgumentParser.parse(arguments: ["--chroma-upscale", "bicubic", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.unexpectedValue(flag: "--flat", value: "false")) {
            _ = try CLIArgumentParser.parse(arguments: ["--flat=false", "a.usm"], resolveInputsOnDisk: false)
        }
        #expect(throws: CLIParseError.unexpectedValue(flag: "--version", value: "1")) {
            _ = try CLIArgumentParser.parse(arguments: ["--version=1"], resolveInputsOnDisk: false)
        }
    }

    @Test
    func `collectUSMFiles expands directories in sorted order, deduplicates, and rejects invalid paths`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bURL = dir.appendingPathComponent("b.usm")
        let aURL = dir.appendingPathComponent("a.usm")
        let txtURL = dir.appendingPathComponent("readme.txt")
        try Data().write(to: bURL)
        try Data().write(to: aURL)
        try Data().write(to: txtURL)

        let files = try CLIArgumentParser.collectUSMFiles(
            from: [dir.path, aURL.path],
            relativeTo: dir
        )
        #expect(files.map(\.lastPathComponent) == ["a.usm", "b.usm"])

        #expect(throws: CLIParseError.notUSMFile(path: txtURL.path)) {
            _ = try CLIArgumentParser.collectUSMFiles(from: [txtURL.path], relativeTo: dir)
        }

        let emptyDir = dir.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(throws: CLIParseError.noUSMInDirectory(path: emptyDir.path)) {
            _ = try CLIArgumentParser.collectUSMFiles(from: [emptyDir.path], relativeTo: dir)
        }
    }

    @Test
    func `Built charlotte-cli executable reports version and emits structured NDJSON errors`() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appendingPathComponent(".build/out/Products/Debug/charlotte-cli"),
            packageRoot.appendingPathComponent(".build/debug/charlotte-cli"),
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/charlotte-cli"),
        ]
        guard let cliURL = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return
        }

        let runner = FFmpegRunner()
        let versionResult = try await runner.runRaw(
            executableURL: cliURL,
            arguments: ["--version"],
            captureStdout: true,
            captureStderr: true
        )
        #expect(versionResult.exitCode == 0)
        #expect(versionResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "Charlotte 3.0.2.")

        let errorResult = try await runner.runRaw(
            executableURL: cliURL,
            arguments: ["--json"],
            captureStdout: true,
            captureStderr: true
        )
        #expect(errorResult.exitCode == 1)
        let lines = errorResult.stdoutText.split(separator: "\n")
        #expect(lines.count >= 2)
        #expect(lines[0].contains(#""type":"session_start""#))
        #expect(lines[1].contains(#""type":"error""#))
    }
}
