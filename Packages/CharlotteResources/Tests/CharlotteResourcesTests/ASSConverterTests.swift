import Foundation
import Testing
@testable import CharlotteResources

@Suite("ASSConverter")
struct ASSConverterTests {
    private static let expectedTags = #"{\blur1.2\xbord0.0666667}"#
    private static let basicSRT = """
        1
        00:00:01,234 --> 00:00:02,345
        Hello

        """

    @Test func `Truncates timings to centiseconds with exact Dialogue format`() {
        let converter = ASSConverter(srtContent: Self.basicSRT, stem: "Cs_Test_EN", language: .en)
        #expect(converter.dialogLines == [
            "Dialogue: 0,0:00:01.23,0:00:02.34,Default,,0,0,0,,\(Self.expectedTags)Hello",
        ])
    }

    @Test func `Joins multiline cue text with hard ASS line breaks`() {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nOne\nTwo\nThree\n"
        let converter = ASSConverter(srtContent: srt, stem: "Cs_Fontaine_LQ1403901_Edg_EN", language: .en)
        #expect(converter.dialogLines.count == 1)
        #expect(converter.dialogLines[0].hasSuffix(#"One\NTwo\NThree"#))
    }

    @Test func `Parses first block cleanly when UTF-8 BOM is present`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "ASSBOM")
        defer { TestFixtures.removeTempDirectory(root) }

        let srtURL = root.appendingPathComponent("Cs_Test_EN.srt")
        var bomBytes = Data([0xEF, 0xBB, 0xBF])
        bomBytes.append(Data(Self.basicSRT.utf8))
        try bomBytes.write(to: srtURL)

        let converter = try ASSConverter(srtURL: srtURL, language: .en)
        #expect(converter.dialogLines.count == 1)
        #expect(converter.dialogLines[0].hasSuffix("Hello"))
    }

    @Test func `Skips malformed SRT blocks while keeping valid cues`() {
        let srt = """
            abc
            00:00:01,000 --> 00:00:02,000
            No index

            2
            not a timing line
            No timing

            3
            00:00:03,000 --> 00:00:04,000
            Valid

            """
        let converter = ASSConverter(srtContent: srt, stem: "Cs_Test_EN", language: .en)
        #expect(converter.dialogLines.count == 1)
        #expect(converter.dialogLines[0].hasSuffix("Valid"))
    }

    @Test(arguments: [
        (SubtitleLanguage.en, "SDK_SC_Web"),
        (SubtitleLanguage.jp, "SDK_JP_Web"),
        (SubtitleLanguage.chs, "SDK_SC_Web"),
        (SubtitleLanguage.vi, "SDK_SC_Web"),
    ])
    func `Emits official PlayRes 512x288 header and expected font family`(
        language: SubtitleLanguage,
        expectedFont: String
    ) {
        let converter = ASSConverter(srtContent: Self.basicSRT, stem: "Cs_Test_\(language.rawValue)", language: language)
        let rendered = converter.renderASS()

        #expect(rendered.contains("ScriptType: v4.00+"))
        #expect(rendered.contains("PlayResX: 512"))
        #expect(rendered.contains("PlayResY: 288"))
        #expect(rendered.contains("WrapStyle: 1"))
        #expect(rendered.contains("Style: Default,\(expectedFont),10.9,&H00FFFFFF,&H000000FF,&H40303030,&H00484848,0,0,0,0,100.0,100.0,0.0,0.0,1,0.05,0,2,13,13,17,1"))
        #expect(rendered.contains("[Events]"))
    }

    @Test func `Converts HTML formatting and RGB font color to BGR ASS overrides`() {
        let srt = """
            1
            00:00:01,000 --> 00:00:02,000
            <b>bold</b> <i>it</i> <u>ul</u> <font color="#A1B2C3">red</font>

            2
            00:00:03,000 --> 00:00:04,000
            <font color=#0D0E0F>unquoted</font>

            """
        let rendered = ASSConverter(srtContent: srt, stem: "Cs_Test_EN", language: .en).renderASS()

        #expect(rendered.contains(#"{\b1}bold{\b0}"#))
        #expect(rendered.contains(#"{\i1}it{\i0}"#))
        #expect(rendered.contains(#"{\u1}ul{\u0}"#))
        #expect(rendered.contains(#"{\c&HC3B2A1&}red"#))
        #expect(rendered.contains(#"{\c&H0F0E0D&}unquoted"#))
        let eventsSection = rendered.components(separatedBy: "[Events]")[1]
        #expect(!eventsSection.contains("<"))
    }

    @Test func `Applies VIDEO_END_FIXES truncation for Cs_Natlan_AQ50120901_MVBT_VI`() {
        let srt = """
            1
            00:01:05,000 --> 00:01:06,000
            Before end

            2
            00:01:06,530 --> 00:01:08,000
            Appended trailing cue

            3
            00:01:10,000 --> 00:01:12,000
            Also past video end

            """
        let converter = ASSConverter(srtContent: srt, stem: "Cs_Natlan_AQ50120901_MVBT_VI", language: .vi)
        #expect(converter.dialogLines.count == 1)
        #expect(converter.dialogLines[0].hasSuffix("Before end"))
    }

    @Test func `convertFile writes exact .ass output atomically and returns nil for empty SRT`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "ASSWrite")
        defer { TestFixtures.removeTempDirectory(root) }

        let srtURL = root.appendingPathComponent("Cs_Sample_JP.srt")
        try Self.basicSRT.write(to: srtURL, atomically: true, encoding: .utf8)
        let outDir = root.appendingPathComponent("nested/ass-out", isDirectory: true)

        let written = try #require(
            try ASSConverter.convertFile(srtURL: srtURL, language: .jp, outputDirectory: outDir)
        )
        #expect(written.lastPathComponent == "Cs_Sample_JP.ass")
        let content = try String(contentsOf: written, encoding: .utf8)
        #expect(content.contains("Style: Default,SDK_JP_Web,10.9,"))
        #expect(content.hasSuffix("Dialogue: 0,0:00:01.23,0:00:02.34,Default,,0,0,0,,\(Self.expectedTags)Hello"))

        let emptySRT = root.appendingPathComponent("Cs_Empty_EN.srt")
        try Data("   \n\n  ".utf8).write(to: emptySRT)
        #expect(try ASSConverter.convertFile(srtURL: emptySRT, language: .en, outputDirectory: outDir) == nil)
    }

    @Test func `CharlottePaths resolves environment overrides cleanly`() {
        let resolved = CharlottePaths.resolve(
            environment: [
                "CHARLOTTE_DATA_DIR": "/tmp/custom-data",
                "CHARLOTTE_CACHE_DIR": "/tmp/custom-cache",
                "CHARLOTTE_CARDS_DIR": "/tmp/custom-cards",
            ]
        )
        #expect(resolved.dataDirectory.path == "/tmp/custom-data")
        #expect(resolved.cacheDirectory.path == "/tmp/custom-cache")
        #expect(resolved.cardsDataDirectory.path == "/tmp/custom-cards")
        #expect(resolved.keysFileURL.path == "/tmp/custom-data/keys.json")
        #expect(resolved.subtitlesDirectory.path == "/tmp/custom-data/Subtitle")
        #expect(resolved.fontsDirectory.path == "/tmp/custom-data/font")
    }
}
