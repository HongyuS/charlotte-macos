// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteResources
import CryptoKit
import Foundation
import Testing

@Suite("RunOptions & CharlotteSettings (v3.0.2 Parity)")
struct RunOptionsAndSettingsTests {
    // MARK: - RunOptions Parity (MonsieurVerite/RunOptionsTests.cs)

    @Test
    func `Defaults spell only the flags that are on`() {
        let options = RunOptions()
        #expect(
            options.toCLIArguments() == [
                "--default-audio", "ja",
                "--default-sub", "EN",
                "--audio-codec", "flac",
                "--skip-existing",
                "--effect-cards",
            ]
        )
    }

    @Test
    func `Default languages, codec, preset, and resolutions are valid`() {
        let options = RunOptions()
        #expect(AudioLanguage.allCases.contains(options.defaultAudio))
        #expect(SubtitleLanguage.allCases.contains(options.defaultSubtitle))
        #expect(AudioCodec.allCases.contains(options.audioCodec))
        #expect(X265Preset.allCases.contains(options.effectivePreset))
        #expect(RunOptions.supportedResolutions.contains(options.resolution))
    }

    @Test
    func `Encode options store only a departure from defaults`() throws {
        var options = RunOptions()
        #expect(options.crf == nil)
        #expect(options.preset == nil)

        options.effectiveCRF = RunOptions.defaultCRF
        options.effectivePreset = RunOptions.defaultPreset
        #expect(options.crf == nil)
        #expect(options.preset == nil)

        options.effectiveCRF = 16
        options.effectivePreset = .slower
        let encoded = try JSONEncoder().encode(options)
        let loaded = try JSONDecoder().decode(RunOptions.self, from: encoded)
        #expect(loaded.crf == 16)
        #expect(loaded.preset == .slower)

        let explicitDefaultsJSON = Data(#"{"crf": 13.0, "preset": "slow"}"#.utf8)
        let normalized = try JSONDecoder().decode(RunOptions.self, from: explicitDefaultsJSON)
        #expect(normalized.crf == nil)
        #expect(normalized.preset == nil)
    }

    @Test
    func `CRF is clamped to x265 valid range 0 to 51`() {
        var options = RunOptions()
        options.effectiveCRF = 80
        #expect(options.crf == 51)

        options.effectiveCRF = -1
        #expect(options.crf == 0)

        let constructed = RunOptions(crf: 99)
        #expect(constructed.crf == 51)
    }

    @Test(arguments: [
        (X265Preset.ultrafast, false),
        (X265Preset.medium, false),
        (X265Preset.slow, true),
        (X265Preset.slower, true),
        (X265Preset.veryslow, true),
        (X265Preset.placebo, true),
    ])
    func `Effort knobs ride with slow presets`(preset: X265Preset, includesEffort: Bool) {
        let expected = includesEffort
            ? "\(RunOptions.x265Tuning):\(RunOptions.x265Effort)"
            : RunOptions.x265Tuning
        #expect(RunOptions.defaultX265Params(for: preset) == expected)
    }

    @Test
    func `Untouched x265 param lines follow preset changes`() {
        var options = RunOptions()
        #expect(
            options.x265ParamLines
                == RunOptions.defaultX265Params(for: RunOptions.defaultPreset).replacingOccurrences(of: ":", with: "\n")
        )

        options.preset = .fast
        #expect(options.x265ParamLines == RunOptions.x265Tuning.replacingOccurrences(of: ":", with: "\n"))
        #expect(options.x265Params == nil)
    }

    @Test
    func `Retyping built-in tuning normalizes back to nil`() {
        var options = RunOptions()
        let formatted = RunOptions.defaultX265Params(for: options.effectivePreset)
            .replacingOccurrences(of: ":", with: " \r\n\r\n")
        options.x265ParamLines = formatted
        #expect(options.x265Params == nil)
    }

    @Test
    func `Edited x265 param lines are colon-joined and survive preset changes`() {
        var options = RunOptions()
        options.x265ParamLines = "rd=4\r\n  psy-rd=2.0 \r\n\r\naq-mode=3:no-sao=1\n"
        #expect(options.x265Params == "rd=4:psy-rd=2.0:aq-mode=3:no-sao=1")
        #expect(options.x265ParamLines == "rd=4\npsy-rd=2.0\naq-mode=3\nno-sao=1")

        options.preset = .fast
        #expect(options.x265Params == "rd=4:psy-rd=2.0:aq-mode=3:no-sao=1")
    }

    @Test
    func `Cleared x265 param lines represent bare preset and stay cleared across preset changes`() {
        var options = RunOptions()
        options.x265ParamLines = ""
        #expect(options.x265Params == "")

        options.preset = .fast
        #expect(options.x265Params == "")
        #expect(options.x265ParamLines == "")
    }

    @Test
    func `x265 params CLI flag follows all three states`() {
        var options = RunOptions(hardSub: true)
        #expect(!options.toCLIArguments().contains("--x265-params"))

        options.x265Params = ""
        #expect(Array(options.toCLIArguments().suffix(2)) == ["--x265-params", ""])

        options.x265Params = "rd=6"
        #expect(Array(options.toCLIArguments().suffix(2)) == ["--x265-params", "rd=6"])
    }

    @Test
    func `Every toggle spells its exact CLI flag`() {
        let options = RunOptions(
            defaultAudio: .en,
            defaultSubtitle: .jp,
            audioCodec: .opus,
            skipExisting: true,
            flatOutput: true,
            keepIntermediates: true,
            applyRestoration: true,
            hardSub: true,
            effectCards: true,
            upscaleHeight: 2160
        )

        #expect(
            options.toCLIArguments() == [
                "--default-audio", "en",
                "--default-sub", "JP",
                "--audio-codec", "opus",
                "--no-cleanup",
                "--skip-existing",
                "--flat",
                "--vapoursynth",
                "--hard-sub",
                "--effect-cards",
                "--upscale", "2160",
                "--crf", "13",
                "--preset", "slow",
            ]
        )
    }

    @Test(arguments: [
        (true, false, nil as Int?, ["--vapoursynth"]),
        (false, true, nil as Int?, ["--hard-sub"]),
        (false, false, 1440 as Int?, ["--upscale", "1440"]),
    ])
    func `Encoder settings ride with whichever option re-encodes`(
        restoration: Bool,
        hardSub: Bool,
        upscale: Int?,
        expectedFlag: [String]
    ) {
        var options = RunOptions(
            skipExisting: false,
            effectCards: true,
            crf: 18,
            preset: .medium,
            x265Params: "aq-mode=3"
        )
        #expect(!options.reencodes)
        #expect(!options.toCLIArguments().contains("--crf"))

        options.effectCards = false
        options.applyRestoration = restoration
        options.hardSub = hardSub
        options.upscaleHeight = upscale
        #expect(options.reencodes)
        #expect(
            options.toCLIArguments() == [
                "--default-audio", "ja",
                "--default-sub", "EN",
                "--audio-codec", "flac",
            ] + expectedFlag + [
                "--crf", "18",
                "--preset", "medium",
                "--x265-params", "aq-mode=3",
            ]
        )
    }

    @Test
    func `CRF formats with invariant decimal dot`() {
        #expect(RunOptions.formatCRF(13.0) == "13")
        #expect(RunOptions.formatCRF(13.5) == "13.5")
        #expect(RunOptions.formatCRF(0.0) == "0")
        #expect(RunOptions.formatCRF(18.25) == "18.25")

        let options = RunOptions(applyRestoration: true, crf: 13.5)
        #expect(options.toCLIArguments().contains("13.5"))
    }

    @Test
    func `SHA-256 encodeDefaultsFingerprint matches MonsieurVerite specification`() {
        let canonicalPayload = [
            "slow",
            "13",
            RunOptions.x265Tuning,
            RunOptions.x265Effort,
            "slow,slower,veryslow,placebo",
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(canonicalPayload.utf8))
        let expected = String(digest.map { String(format: "%02X", $0) }.joined().prefix(16))

        #expect(RunOptions.encodeDefaultsFingerprint == expected)
        #expect(RunOptions.encodeDefaultsFingerprint.count == 16)
    }

    // MARK: - CharlotteSettings & SettingsStore Parity (MonsieurVerite/SettingsTests.cs)

    @Test
    func `Settings round-trip atomically through disk including RunOptions`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"))
        var saved = CharlotteSettings(
            sourceDirectories: ["/tmp/usm-7.1", "/tmp/usm-7.2"],
            outputDirectory: dir.appendingPathComponent("out").path,
            language: .jaJP
        )
        saved.options.defaultAudio = .en
        saved.options.defaultSubtitle = .jp
        saved.options.audioCodec = .opus
        saved.options.applyRestoration = true
        saved.options.crf = 16
        saved.options.x265Params = "aq-mode=3"

        try store.save(saved)
        let loaded = store.load()

        #expect(loaded.loadError == nil)
        #expect(!loaded.didResetEncodeOptions)
        #expect(loaded.settings == saved)
        #expect(loaded.settings.options.toCLIArguments() == saved.options.toCLIArguments())
    }

    @Test
    func `Default outputDirectory is ~/Movies/Charlotte`() {
        let fakeHome = URL(fileURLWithPath: "/tmp/charlotte-home", isDirectory: true)
        #expect(
            CharlotteSettings.defaultOutputDirectory(homeDirectory: fakeHome)
                == "/tmp/charlotte-home/Movies/Charlotte"
        )
    }

    @Test
    func `Settings with missing or stale encodeDefaults auto-reset encode options`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("settings.json")
        let oldJSON = """
        {
          "options": {
            "defaultAudio": "en",
            "crf": 13.5,
            "preset": "slower",
            "x265Params": "rd=6"
          }
        }
        """
        try Data(oldJSON.utf8).write(to: fileURL)

        let store = SettingsStore(fileURL: fileURL)
        let loaded = store.load()

        #expect(loaded.loadError == nil)
        #expect(loaded.didResetEncodeOptions)
        #expect(loaded.settings.options.crf == nil)
        #expect(loaded.settings.options.preset == nil)
        #expect(loaded.settings.options.x265Params == nil)
        #expect(loaded.settings.options.defaultAudio == .en)
        #expect(loaded.settings.encodeDefaults == RunOptions.encodeDefaultsFingerprint)
    }

    @Test
    func `Legacy single sourceDirectory migrates cleanly and is never written back`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("settings.json")
        try Data(#"{"sourceDirectory": "/tmp/cutscenes"}"#.utf8).write(to: fileURL)

        let store = SettingsStore(fileURL: fileURL)
        let loaded = store.load()
        #expect(loaded.settings.sourceDirectories == ["/tmp/cutscenes"])

        try store.save(loaded.settings)
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!raw.contains("\"sourceDirectory\""))
        #expect(raw.contains("\"sourceDirectories\""))
    }

    @Test
    func `Missing or corrupt settings file falls back cleanly to defaults`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)

        let missing = store.load()
        #expect(missing.loadError == nil)
        #expect(missing.settings.options.defaultAudio == .ja)
        #expect(missing.settings.options.skipExisting)
        #expect(missing.settings.checkForUpdatesOnStartup)

        try Data("{ not json".utf8).write(to: fileURL)
        let corrupt = store.load()
        #expect(corrupt.settings.options.defaultAudio == .ja)
        let loadError = try #require(corrupt.loadError)
        #expect(loadError.contains(fileURL.path))
    }

    @Test(arguments: ["", "xx-QQ", "de-DE"])
    func `Unknown language code falls back to en-US`(badLang: String) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("settings.json")
        try Data(#"{"language": "\#(badLang)"}"#.utf8).write(to: fileURL)
        let loaded = SettingsStore(fileURL: fileURL).load()
        #expect(loaded.settings.language == .enUS)
    }

    @Test
    func `Settings round-trips manualGameDirectories and decodes legacy JSON without the key`() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("settings.json")
        let store = SettingsStore(fileURL: fileURL)

        // 1. Legacy JSON lacking `manualGameDirectories` decodes cleanly with empty array.
        let legacyJSON = """
        {
          "sourceDirectories": ["/tmp/usm"],
          "outputDirectory": "/tmp/out",
          "language": "zh-CN",
          "encodeDefaults": "\(RunOptions.encodeDefaultsFingerprint)"
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL)
        let legacyLoaded = store.load()
        #expect(legacyLoaded.loadError == nil)
        #expect(legacyLoaded.settings.manualGameDirectories.isEmpty)
        #expect(legacyLoaded.settings.language == .zhCN)

        // 2. Saving and reloading preserves multiple CN + Global manual game directories.
        var updated = legacyLoaded.settings
        updated.manualGameDirectories = ["/tmp/Games/Genshin/CN_Game", "/tmp/Games/Genshin/OS_Game"]
        try store.save(updated)

        let roundTripped = store.load()
        #expect(roundTripped.loadError == nil)
        #expect(roundTripped.settings.manualGameDirectories == [
            "/tmp/Games/Genshin/CN_Game",
            "/tmp/Games/Genshin/OS_Game",
        ])
    }

    @Test
    func `UpscaleModel and ChromaUpscaleMode preserve 1080p zero-NN invariant, CLI flags, and legacy JSON compatibility`() throws {
        // 1. Persisting R16F96 + ArtCNN Chroma while resolution is 1080p (upscaleHeight == nil)
        //    MUST NOT trigger re-encoding or emit upscale model CLI flags.
        var options = RunOptions(
            applyRestoration: false,
            hardSub: false,
            effectCards: true,
            upscaleHeight: nil,
            upscaleModel: .r16f96,
            chromaUpscaleMode: .artcnnR8F64Chroma
        )
        #expect(!options.upscales)
        #expect(!options.reencodes)
        #expect(!options.toCLIArguments().contains("--upscale-model"))
        #expect(!options.toCLIArguments().contains("--chroma-upscale"))

        // 2. Enabling upscaling (2160p) emits non-default model flags cleanly.
        options.upscaleHeight = 2160
        #expect(options.upscales)
        #expect(options.reencodes)
        let cliArgs = options.toCLIArguments()
        #expect(cliArgs.contains("--upscale-model"))
        #expect(cliArgs.contains("r16f96"))
        #expect(cliArgs.contains("--chroma-upscale"))
        #expect(cliArgs.contains("artcnn"))

        // 3. Round-trip Codable preserves both fields; legacy JSON without them defaults cleanly.
        let encoded = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(RunOptions.self, from: encoded)
        #expect(decoded.upscaleModel == .r16f96)
        #expect(decoded.chromaUpscaleMode == .artcnnR8F64Chroma)

        let legacyOptions = try JSONDecoder().decode(RunOptions.self, from: Data(#"{"upscaleHeight": 1440}"#.utf8))
        #expect(legacyOptions.upscaleHeight == 1440)
        #expect(legacyOptions.upscaleModel == .r8f64)
        #expect(legacyOptions.chromaUpscaleMode == .lanczos3)
    }

    @Test
    func `VideoQualityPreset derives accurately, preserves orthogonal flags, and detects custom tweaks`() {
        var options = RunOptions()
        // Factory default remains 1080p lossless.
        #expect(options.videoQualityPreset == .originalLossless)
        #expect(!options.reencodes)

        // Set non-default orthogonal content/audio options that presets must NEVER overwrite.
        options.hardSub = true
        options.effectCards = false
        options.defaultAudio = .zh
        options.defaultSubtitle = .chs
        options.audioCodec = .opus

        // Fast 4K
        options.apply(.fast4K)
        #expect(options.videoQualityPreset == .fast4K)
        #expect(options.applyRestoration == true)
        #expect(options.upscaleHeight == 2160)
        #expect(options.upscaleModel == .r8f64)
        #expect(options.chromaUpscaleMode == .lanczos3)
        #expect(options.upscalePrecision == .fp32)
        #expect(options.encoderMode == .videoToolboxFast)
        #expect(options.crf == nil)
        #expect(options.hardSub == true)
        #expect(options.effectCards == false)
        #expect(options.defaultAudio == .zh)
        #expect(options.defaultSubtitle == .chs)
        #expect(options.audioCodec == .opus)

        // Balanced 4K (uses x265 medium)
        options.apply(.balanced4K)
        #expect(options.videoQualityPreset == .balanced4K)
        #expect(options.upscaleModel == .r8f64)
        #expect(options.chromaUpscaleMode == .artcnnR8F64Chroma)
        #expect(options.encoderMode == .libx265)
        #expect(options.crf == nil && options.preset == .medium && options.x265Params == nil)
        #expect(options.effectivePreset == .medium)
        #expect(options.hardSub == true && options.effectCards == false)

        // Switching Balanced 4K preset away from medium (e.g. slow) classifies as .custom.
        var balancedTweaked = options
        balancedTweaked.effectivePreset = .slow
        #expect(balancedTweaked.videoQualityPreset == .custom)

        // Archival 4K (retains x265 slow + x265Effort)
        options.apply(.archival4K)
        #expect(options.videoQualityPreset == .archival4K)
        #expect(options.upscaleModel == .r16f96)
        #expect(options.chromaUpscaleMode == .artcnnR8F64Chroma)
        #expect(options.encoderMode == .libx265)
        #expect(options.preset == nil && options.effectivePreset == .slow)

        // Single-field deviations must immediately classify as .custom.
        var tweaked = options
        tweaked.upscalePrecision = .fp16
        #expect(tweaked.videoQualityPreset == .custom)

        tweaked = options
        tweaked.upscaleHeight = 1440
        #expect(tweaked.videoQualityPreset == .custom)

        tweaked = options
        tweaked.effectiveCRF = 15
        #expect(tweaked.videoQualityPreset == .custom)

        tweaked = options
        tweaked.effectivePreset = .medium
        #expect(tweaked.videoQualityPreset == .custom)

        tweaked = options
        tweaked.x265Params = "aq-mode=2"
        #expect(tweaked.videoQualityPreset == .custom)

        // Applying Balanced 4K clears leftover custom CRF / x265Params and sets preset to .medium.
        tweaked.apply(.balanced4K)
        #expect(tweaked.videoQualityPreset == .balanced4K)
        #expect(tweaked.crf == nil && tweaked.preset == .medium && tweaked.x265Params == nil)

        // Returning to Original 1080p clears restoration & upscale while preserving hardSub / effectCards.
        tweaked.apply(.originalLossless)
        #expect(tweaked.videoQualityPreset == .originalLossless)
        #expect(tweaked.applyRestoration == false)
        #expect(tweaked.upscaleHeight == nil)
        #expect(tweaked.hardSub == true && tweaked.effectCards == false)

        // CLI usage help lists the 3 recommended 4K flag combinations.
        #expect(CLIArgumentParser.usageText.contains("Recommended 4K Combinations:"))
        #expect(CLIArgumentParser.usageText.contains("-vs -up 2160 --encoder-mode videotoolbox"))
        #expect(CLIArgumentParser.usageText.contains("-vs -up 2160 --chroma-upscale artcnn -preset medium"))
        #expect(CLIArgumentParser.usageText.contains("-vs -up 2160 --upscale-model r16f96 --chroma-upscale artcnn"))
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-settings-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
