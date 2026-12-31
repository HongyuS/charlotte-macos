import Foundation
import Testing
@testable import CharlotteResources

@Suite("FontManager")
struct FontManagerTests {
    @Test(arguments: SubtitleLanguage.allCases)
    func `Maps JP to SDK_JP_Web and all other 14 languages to SDK_SC_Web`(language: SubtitleLanguage) {
        let font = FontManager.gameFont(for: language)
        if language == .jp {
            #expect(font == .jp)
            #expect(font.expectedFamilyName == "SDK_JP_Web")
            #expect(font.fileName == "ja-jp.ttf")
        } else {
            #expect(font == .sc)
            #expect(font.expectedFamilyName == "SDK_SC_Web")
            #expect(font.fileName == "zh-cn.ttf")
        }
    }

    @Test func `CoreText accepts matching SDK_JP_Web and SDK_SC_Web fonts and rejects mismatches`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "FontCoreText")
        defer { TestFixtures.removeTempDirectory(root) }

        let jpURL = root.appendingPathComponent("ja-jp.ttf")
        let scURL = root.appendingPathComponent("zh-cn.ttf")
        let hsrURL = root.appendingPathComponent("hsr-wrong.ttf")
        let corruptURL = root.appendingPathComponent("corrupt.ttf")

        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "SDK_JP_Web").write(to: jpURL)
        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "SDK_SC_Web").write(to: scURL)
        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "StarRail_WrongFont").write(to: hsrURL)
        try Data("not a valid font".utf8).write(to: corruptURL)

        #expect(throws: Never.self) {
            try FontManager.validateFontFile(at: jpURL, expectedKind: .jp)
            try FontManager.validateFontFile(at: scURL, expectedKind: .sc)
        }

        // Cross-swapped family must fail CoreText family check.
        let swapError = #expect(throws: FontManagerError.self) {
            try FontManager.validateFontFile(at: jpURL, expectedKind: .sc)
        }
        #expect(swapError == .fontFamilyMismatch(url: jpURL, expected: "SDK_SC_Web", actual: ["SDK_JP_Web"]))

        // Mismatched other-game font must fail CoreText family check.
        let hsrError = #expect(throws: FontManagerError.self) {
            try FontManager.validateFontFile(at: hsrURL, expectedKind: .jp)
        }
        #expect(hsrError == .fontFamilyMismatch(url: hsrURL, expected: "SDK_JP_Web", actual: ["StarRail_WrongFont"]))

        // Corrupt non-font file fails cleanly.
        let corruptError = #expect(throws: FontManagerError.self) {
            try FontManager.validateFontFile(at: corruptURL, expectedKind: .jp)
        }
        #expect(corruptError == .unreadableFontFile(corruptURL))

        // Real macOS system font also gets rejected as wrong family.
        let systemFont = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        if FileManager.default.fileExists(atPath: systemFont.path) {
            let sysError = #expect(throws: FontManagerError.self) {
                try FontManager.validateFontFile(at: systemFont, expectedKind: .sc)
            }
            if case .fontFamilyMismatch(_, let expected, let actual) = sysError {
                #expect(expected == "SDK_SC_Web")
                #expect(!actual.contains("SDK_SC_Web"))
            } else {
                Issue.record("Expected fontFamilyMismatch for system Helvetica font, got \(String(describing: sysError))")
            }
        }
    }

    @Test func `Anchoring guard accepts only GenshinImpact_Data and YuanShen_Data`() {
        let validGlobal = URL(fileURLWithPath: "/tmp/OS_Game/GenshinImpact_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font")
        let validCN = URL(fileURLWithPath: "/tmp/CN_Game/YuanShen_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font")
        let invalidHSR = URL(fileURLWithPath: "/tmp/HSR/StarRail_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font")
        let invalidZZZ = URL(fileURLWithPath: "/tmp/ZZZ/ZenlessZoneZero_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font")
        let invalidPP = URL(fileURLWithPath: "/tmp/PP/PetitPlanet_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font")

        #expect(FontManager.isAnchoredGenshinFontDirectory(validGlobal))
        #expect(FontManager.isAnchoredGenshinFontDirectory(validCN))
        #expect(!FontManager.isAnchoredGenshinFontDirectory(invalidHSR))
        #expect(!FontManager.isAnchoredGenshinFontDirectory(invalidZZZ))
        #expect(!FontManager.isAnchoredGenshinFontDirectory(invalidPP))
    }

    @Test func `Atomically caches verified fonts and rejects mismatched game fonts`() throws {
        let root = try TestFixtures.makeTempDirectory(prefix: "FontCache")
        defer { TestFixtures.removeTempDirectory(root) }

        let paths = CharlottePaths(
            dataDirectory: root.appendingPathComponent("AppSupport/Charlotte", isDirectory: true),
            cacheDirectory: root.appendingPathComponent("Caches/Charlotte", isDirectory: true)
        )

        // Build a CN YuanShen_Data install where ja-jp.ttf is valid and zh-cn.ttf has a wrong family.
        let cnGame = root.appendingPathComponent("CN_Game", isDirectory: true)
        let cnFonts = cnGame.appendingPathComponent(
            "YuanShen_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: cnFonts, withIntermediateDirectories: true)
        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "SDK_JP_Web")
            .write(to: cnFonts.appendingPathComponent("ja-jp.ttf"))
        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "Wrong_ZZZ_SC")
            .write(to: cnFonts.appendingPathComponent("zh-cn.ttf"))

        // Build an OS GenshinImpact_Data install with a valid zh-cn.ttf.
        let osGame = root.appendingPathComponent("OS_Game", isDirectory: true)
        let osFonts = osGame.appendingPathComponent(
            "GenshinImpact_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: osFonts, withIntermediateDirectories: true)
        try TestFixtures.makeSyntheticTrueTypeFont(familyName: "SDK_SC_Web")
            .write(to: osFonts.appendingPathComponent("zh-cn.ttf"))

        let cnInstall = try #require(WineGameDiscovery.validateGameDirectory(cnGame, source: .crossOver))
        let osInstall = try #require(WineGameDiscovery.validateGameDirectory(osGame, source: .crossOver))

        let manager = FontManager(paths: paths)
        let result = manager.ensureFontsCached(from: [cnInstall, osInstall])

        #expect(result.isComplete)
        #expect(result.newlyCopied == [.jp, .sc])
        #expect(result.missing.isEmpty)
        #expect(FileManager.default.fileExists(atPath: paths.fontsDirectory.appendingPathComponent("ja-jp.ttf").path))
        #expect(FileManager.default.fileExists(atPath: paths.fontsDirectory.appendingPathComponent("zh-cn.ttf").path))

        // Second run finds both already cached and copies nothing.
        let second = manager.ensureFontsCached(from: [])
        #expect(second.isComplete)
        #expect(second.newlyCopied.isEmpty)
    }
}
