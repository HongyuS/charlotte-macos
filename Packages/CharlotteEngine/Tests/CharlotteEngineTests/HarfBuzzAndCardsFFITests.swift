// SPDX-License-Identifier: GPL-3.0-only

import CCharlotteCards
import CharlotteEngine
import CharlotteMedia
import CharlotteResources
import Foundation
import Testing

@Suite("Rust CCharlotteCards FFI, HarfBuzzSubsetter & CardTextBurns")
struct HarfBuzzAndCardsFFITests {
    @Test
    func `CCharlotteCards native Rust library links and executes real FFI round-trip`() throws {
        #if CHARLOTTE_HAS_RUST_CARDS
        #expect(CardContext.isNativeLibraryLinked)
        #expect(CardContext.statusMessage(for: Int32(CHARLOTTE_CARD_OK.rawValue)) == "ok")
        #expect(CardContext.statusMessage(for: Int32(CHARLOTTE_CARD_ERR_NOT_FOUND.rawValue)).contains("not found"))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Missing card stem reports clean native diagnostic error without crashing.
        #expect(throws: CharlotteCardsError.self) {
            _ = try CardContext(
                dataDirectory: dir,
                stem: "NonExistentCard",
                language: .en,
                width: 64,
                height: 32
            )
        }

        // Path traversal stem is rejected by Rust FFI.
        #expect(throws: CharlotteCardsError.self) {
            _ = try CardContext(
                dataDirectory: dir,
                stem: "../escape",
                language: .en,
                width: 64,
                height: 32
            )
        }

        // Synthetic minimal display-list JSON exercising open -> generate_text_ass -> render_frame -> composite_frame_rgb -> close.
        let syntheticCardJSON = """
        {
          "first": 10,
          "clamped": [],
          "linear": [],
          "materials": {},
          "meshes": {},
          "frames": [
            [{"ass": true}],
            []
          ],
          "effects": {
            "main": {
              "outline": {"distance": [1.0, 1.0], "color": "&H000000&", "alpha": 0.5},
              "shadow": {"distance": [1.0, 1.0], "color": "&H000000&", "alpha": 0.5}
            }
          },
          "card": {
            "placement": [
              [1.0, 0.0, 1280.0],
              [0.0, 1.0, 720.0],
              [0.0, 0.0, 1.0]
            ],
            "show": 333.333,
            "hide": 400.0,
            "lead": 0.0,
            "fit_at": 0.0,
            "text_blur": 0.0,
            "curves": {
              "content": [[0.0, 1.0, 0.0, 0.0], [1.0, 1.0, 0.0, 0.0]],
              "alpha": {
                "title": [[0.0, 1.0, 0.0, 0.0], [1.0, 1.0, 0.0, 0.0]]
              },
              "x": {
                "slide": [[0.0, 0.0, 0.0, 0.0], [1.0, 0.0, 0.0, 0.0]]
              }
            },
            "languages": {
              "EN": [
                {
                  "text": "Synthetic Test",
                  "element": "title",
                  "mover": "slide",
                  "effects": "main",
                  "rest": [0.0, 0.0],
                  "size": 24.0,
                  "scale": 1.0,
                  "slant": 0.0,
                  "italic": false,
                  "widen": 1.0,
                  "ink": [0.0, 0.0],
                  "ink_per_shear": 0.0
                }
              ]
            }
          }
        }
        """
        let cardURL = dir.appendingPathComponent("Cs_SyntheticTest.json")
        try Data(syntheticCardJSON.utf8).write(to: cardURL)

        let context = try CardContext(
            dataDirectory: dir,
            stem: "Cs_SyntheticTest_Boy", // Must strip _Boy suffix automatically!
            language: .en,
            width: 32,
            height: 16
        )
        defer { context.close() }

        #expect(context.metadata.firstFrame == 10)
        #expect(context.metadata.frameCount == 2)
        #expect(context.metadata.width == 32)
        #expect(context.metadata.height == 16)
        #expect(context.metadata.sound == nil)

        let ass = try context.generateTextASS()
        #expect(ass.contains("[Script Info]"))
        #expect(ass.contains("Synthetic Test"))

        let rgba = try context.renderFrame(index: 0)
        #expect(rgba.count == 32 * 16 * 4)

        // Verify `over(back, black, white) = back * (white - black) + black` via Rust composite_frame_rgb:
        // back = 0.5, black = 0.2, white = 0.6 -> expected = 0.5 * (0.6 - 0.2) + 0.2 = 0.4
        let rgbCount = 32 * 16 * 3
        var back = [Float](repeating: 0.5, count: rgbCount)
        let blackBurn = [Float](repeating: 0.2, count: rgbCount)
        let whiteBurn = [Float](repeating: 0.6, count: rgbCount)
        try context.compositeFrameRGB(
            index: 0,
            rgb: &back,
            textOverBlackRGB: blackBurn,
            textOverWhiteRGB: whiteBurn
        )
        #expect(abs(back[0] - 0.4) < 1e-4)

        // Out-of-range frame raises clean native error.
        #expect(throws: CharlotteCardsError.self) {
            _ = try context.renderFrame(index: 99)
        }

        context.close()
        // Closed context rejects subsequent calls safely.
        #expect(throws: CharlotteCardsError.closedContext) {
            _ = try context.generateTextASS()
        }
        #else
        #expect(!CardContext.isNativeLibraryLinked)
        #endif
    }

    @Test
    func `HarfBuzzFontSubsetter subsets real system TrueType font dramatically smaller`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let systemFontCandidates = [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Supplemental/Courier New.ttf",
            "/System/Library/Fonts/Supplemental/Verdana.ttf",
            "/System/Library/Fonts/Geneva.ttf",
        ]
        guard let fontPath = systemFontCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return
        }

        let fontURL = URL(fileURLWithPath: fontPath)
        let subURL = dir.appendingPathComponent("test_EN.ass")
        try Data("Dialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,Hello Charlotte 123\n".utf8).write(to: subURL)
        let outDir = dir.appendingPathComponent("subs", isDirectory: true)

        let subsetter = DefaultFontSubsetter.makeDefault()
        let outputs = try subsetter.subsetFonts(
            fontURLs: [fontURL],
            subtitleURLs: [subURL],
            outputDirectory: outDir
        )
        try #require(outputs.count == 1)

        let originalSize = try Data(contentsOf: fontURL).count
        let subsetSize = try Data(contentsOf: outputs[0]).count
        #expect(subsetSize > 0)

        #if CHARLOTTE_HAS_HARFBUZZ_SUBSET
        #expect(DefaultFontSubsetter.isHarfBuzzLinked)
        // HarfBuzz subsetting a full system font down to ~15 characters must shrink it drastically.
        #expect(subsetSize < originalSize / 2)
        #endif
    }

    @Test
    func `CardTextBurns renders black and white frames and deterministically closes both FFmpeg pipes`() throws {
        let repoToolsFFmpeg = Self.repoRootURL()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: repoToolsFFmpeg.path) else {
            return
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ass = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 64
        PlayResY: 64

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Card,Helvetica,16,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:01.00,Card,,0,0,0,,Hi
        """

        let runner = FFmpegRunner(terminationGracePeriod: 0.5)
        let burns = try CardTextBurns(
            stem: "Cs_BurnTest",
            scriptASS: ass,
            fontsDirectory: dir,
            scriptsDirectory: dir.appendingPathComponent("subs", isDirectory: true),
            firstFrame: 0,
            frameCount: 3,
            width: 64,
            height: 64,
            ffmpegRunner: runner,
            ffmpegURL: repoToolsFFmpeg
        )

        let (black, white) = try burns.frame(at: 0)
        #expect(black.count == 64 * 64 * 3)
        #expect(white.count == 64 * 64 * 3)
        // Corner pixel outside text should remain ~0 on black burn and ~1 on white burn.
        #expect(black[0] < 0.05)
        #expect(white[0] > 0.95)

        // Closing early (before reading frames 1 & 2) must reap BOTH FFmpeg processes cleanly.
        burns.close()
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `CardTextBurns rejects repeated frame reads and unblocks concurrent close without deadlocking`() async throws {
        let repoToolsFFmpeg = Self.repoRootURL()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: repoToolsFFmpeg.path) else {
            return
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ass = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 64
        PlayResY: 64

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Card,Helvetica,16,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:01.00,Card,,0,0,0,,Hi
        """

        let runner = FFmpegRunner(terminationGracePeriod: 0.5)
        let burns = try CardTextBurns(
            stem: "Cs_RepeatAndClose",
            scriptASS: ass,
            fontsDirectory: dir,
            scriptsDirectory: dir.appendingPathComponent("subs", isDirectory: true),
            firstFrame: 0,
            frameCount: 120,
            width: 64,
            height: 64,
            ffmpegRunner: runner,
            ffmpegURL: repoToolsFFmpeg
        )

        // Reading frame 0 twice must fail immediately instead of looping to EOF.
        _ = try burns.frame(at: 0)
        #expect(throws: EngineError.self) {
            _ = try burns.frame(at: 0)
        }

        // Concurrent close() while another OS thread is reading must return promptly without deadlocking
        // and without blocking Swift Concurrency's cooperative thread pool.
        let readTask = Task<Void, Never>(priority: .userInitiated) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    for i in 1..<120 {
                        if (try? burns.frame(at: i)) == nil {
                            break
                        }
                    }
                    continuation.resume()
                }
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        burns.close()
        await readTask.value
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `CardSplicer quantizes NaN and Inf safely and derives IVF frame rate from header`() {
        let input: [Float] = [.nan, .infinity, -.infinity, -0.5, 0.0, 0.5, 1.0, 1.5]
        var output = [UInt8](repeating: 99, count: input.count)
        CardSplicer.quantizeRGBFloatToUInt8(input, into: &output)
        #expect(output == [0, 0, 0, 0, 0, 128, 255, 255])

        let h30 = IVFHeader(
            version: 0, headerSize: 32, fourCC: Data("VP90".utf8),
            width: 64, height: 64, timebaseDenominator: 30, timebaseNumerator: 1, frameCount: 2, unused: 0
        )
        #expect(CardSplicer.frameRateArgument(for: h30) == "30")

        let hNtsc = IVFHeader(
            version: 0, headerSize: 32, fourCC: Data("VP90".utf8),
            width: 64, height: 64, timebaseDenominator: 60000, timebaseNumerator: 1001, frameCount: 2, unused: 0
        )
        #expect(CardSplicer.frameRateArgument(for: hNtsc) == "60000/1001")

        let hZero = IVFHeader(
            version: 0, headerSize: 32, fourCC: Data("VP90".utf8),
            width: 64, height: 64, timebaseDenominator: 0, timebaseNumerator: 0, frameCount: 2, unused: 0
        )
        #expect(CardSplicer.frameRateArgument(for: hZero) == "30")
    }

    @Test
    func `CardSplicer executes full end-to-end Rust composite, CardTextBurns, 2-pass VP9, and zero-copy IVF splice`() async throws {
        #if CHARLOTTE_HAS_RUST_CARDS
        let repoToolsFFmpeg = Self.repoRootURL()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: repoToolsFFmpeg.path) else {
            return
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Create a 6-frame 64x64 VP9 IVF with keyframe interval 2 so splicing frames 2..<4 replaces only that section.
        let y4mURL = dir.appendingPathComponent("input.y4m")
        let ivfURL = dir.appendingPathComponent("Cs_SpliceTest.ivf")
        let oneFrame = Data("FRAME\n".utf8) + Data(repeating: 0x30, count: 64 * 64 * 3 / 2)
        var y4m = Data("YUV4MPEG2 W64 H64 F30:1 Ip A1:1 C420\n".utf8)
        for _ in 0..<6 {
            y4m.append(oneFrame)
        }
        try y4m.write(to: y4mURL)

        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": repoToolsFFmpeg.path]))
        try await runner.runFFmpeg(
            arguments: [
                "-f", "yuv4mpegpipe", "-i", y4mURL.path,
                "-c:v", "libvpx-vp9", "-b:v", "100k", "-g", "2",
                "-f", "ivf", ivfURL.path,
            ],
            errorContext: "Build synthetic VP9 IVF for splice test",
            ffmpegURL: repoToolsFFmpeg
        )

        // 2. Write minimal synthetic card display list covering frames 2..<4 (2 frames).
        let cardsDir = dir.appendingPathComponent("cards", isDirectory: true)
        try FileManager.default.createDirectory(at: cardsDir, withIntermediateDirectories: true)
        let cardJSON = """
        {
          "first": 2,
          "clamped": [],
          "linear": [],
          "materials": {},
          "meshes": {},
          "frames": [
            [{"ass": true}],
            [{"ass": true}]
          ],
          "effects": {
            "main": {
              "outline": {"distance": [1.0, 1.0], "color": "&H000000&", "alpha": 0.5},
              "shadow": {"distance": [1.0, 1.0], "color": "&H000000&", "alpha": 0.5}
            }
          },
          "card": {
            "placement": [
              [1.0, 0.0, 1280.0],
              [0.0, 1.0, 720.0],
              [0.0, 0.0, 1.0]
            ],
            "show": 66.667,
            "hide": 133.334,
            "lead": 0.0,
            "fit_at": 0.0,
            "text_blur": 0.0,
            "curves": {
              "content": [[0.0, 1.0, 0.0, 0.0], [1.0, 1.0, 0.0, 0.0]],
              "alpha": { "title": [[0.0, 1.0, 0.0, 0.0], [1.0, 1.0, 0.0, 0.0]] },
              "x": { "slide": [[0.0, 0.0, 0.0, 0.0], [1.0, 0.0, 0.0, 0.0]] }
            },
            "languages": {
              "EN": [
                {
                  "text": "Card",
                  "element": "title",
                  "mover": "slide",
                  "effects": "main",
                  "rest": [0.0, 0.0],
                  "size": 24.0,
                  "scale": 1.0,
                  "slant": 0.0,
                  "italic": false,
                  "widen": 1.0,
                  "ink": [0.0, 0.0],
                  "ink_per_shear": 0.0
                }
              ]
            }
          }
        }
        """
        try Data(cardJSON.utf8).write(to: cardsDir.appendingPathComponent("Cs_SpliceTest.json"))

        let job = CardOverlayJob(
            stem: "Cs_SpliceTest",
            language: .en,
            cardsDataDirectory: cardsDir,
            fontsDirectory: dir,
            scriptsDirectory: dir.appendingPathComponent("subs", isDirectory: true),
            frameRange: 2..<4,
            sound: nil
        )

        var tracked: [URL] = []
        let splicer = CardSplicer(ffmpegRunner: runner)
        let splicedURL = try await splicer.spliceCard(
            videoURL: ivfURL,
            cardJob: job,
            registerIntermediate: { tracked.append($0) },
            ffmpegURL: repoToolsFFmpeg
        )

        #expect(FileManager.default.fileExists(atPath: splicedURL.path))
        #expect(tracked.contains(splicedURL))
        #expect(runner.activeProcessCount == 0)

        // Verify spliced IVF decodes cleanly via FFmpeg VP9 decoder.
        try await runner.runFFmpeg(
            arguments: ["-i", splicedURL.path, "-f", "null", "-"],
            errorContext: "Verify spliced IVF",
            ffmpegURL: repoToolsFFmpeg
        )
        #endif
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-ffi-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
