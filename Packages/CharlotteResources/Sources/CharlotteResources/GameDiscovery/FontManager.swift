import CoreText
import Foundation

/// Official Genshin Impact cutscene font files.
public enum GameFontKind: String, Sendable, CaseIterable, Codable, Hashable {
    case jp
    case sc

    /// Exact filename inside `StreamingAssets/MiHoYoSDKRes/HttpServerResources/font/`.
    public var fileName: String {
        switch self {
        case .jp: "ja-jp.ttf"
        case .sc: "zh-cn.ttf"
        }
    }

    /// Expected OpenType/TrueType CoreText family name (`kCTFontFamilyNameAttribute`).
    public var expectedFamilyName: String {
        switch self {
        case .jp: "SDK_JP_Web"
        case .sc: "SDK_SC_Web"
        }
    }
}

/// Errors produced during font discovery, CoreText validation, or atomic caching.
public enum FontManagerError: Error, Sendable, Equatable, LocalizedError {
    case fontFileMissing(URL)
    case unreadableFontFile(URL)
    case fontFamilyMismatch(url: URL, expected: String, actual: [String])
    case unanchoredSourceDirectory(URL)
    case copyFailed(source: URL, destination: URL, message: String)

    public var errorDescription: String? {
        switch self {
        case .fontFileMissing(let url):
            "Font file not found at \(url.path)."
        case .unreadableFontFile(let url):
            "CoreText could not read font descriptors from \(url.path)."
        case .fontFamilyMismatch(let url, let expected, let actual):
            "Font family mismatch at \(url.path): expected '\(expected)', found \(actual)."
        case .unanchoredSourceDirectory(let url):
            "Font source directory is not anchored under GenshinImpact_Data or YuanShen_Data: \(url.path)."
        case .copyFailed(let source, let destination, let message):
            "Failed to copy font from \(source.path) to \(destination.path): \(message)"
        }
    }
}

/// Result of inspecting or caching the two official Genshin Impact game fonts.
public struct FontSyncResult: Sendable, Equatable {
    public let cachedFonts: [GameFontKind: URL]
    public let newlyCopied: Set<GameFontKind>
    public let missing: Set<GameFontKind>
    public let rejectedSources: [GameFontKind: FontManagerError]

    public var isComplete: Bool {
        missing.isEmpty
    }

    public init(
        cachedFonts: [GameFontKind: URL],
        newlyCopied: Set<GameFontKind>,
        missing: Set<GameFontKind>,
        rejectedSources: [GameFontKind: FontManagerError]
    ) {
        self.cachedFonts = cachedFonts
        self.newlyCopied = newlyCopied
        self.missing = missing
        self.rejectedSources = rejectedSources
    }
}

/// Manages local Genshin Impact font discovery, CoreText family verification (`SDK_JP_Web` /
/// `SDK_SC_Web`), and atomic caching into `~/Library/Application Support/Charlotte/font/`.
public struct FontManager: Sendable {
    public let paths: CharlottePaths
    public let gameDiscovery: WineGameDiscovery

    public init(
        paths: CharlottePaths = .resolve(),
        gameDiscovery: WineGameDiscovery = WineGameDiscovery()
    ) {
        self.paths = paths
        self.gameDiscovery = gameDiscovery
    }

    /// Returns the official font kind (`SDK_JP_Web` for `JP`, `SDK_SC_Web` for all other languages).
    public static func gameFont(for language: SubtitleLanguage) -> GameFontKind {
        language.fontKind
    }

    /// Returns the official font kind for a raw upstream language code (e.g. `"JP"`, `"EN"`, `"CHS"`).
    public static func gameFont(forLanguageCode code: String) -> GameFontKind {
        code.uppercased() == "JP" ? .jp : .sc
    }

    /// Destination URL in `~/Library/Application Support/Charlotte/font/<fileName>`.
    public func cachedFontURL(for kind: GameFontKind) -> URL {
        paths.fontsDirectory.appendingPathComponent(kind.fileName, isDirectory: false)
    }

    /// Reads CoreText family names (`kCTFontFamilyNameAttribute`) from a local font file using
    /// `CTFontManagerCreateFontDescriptorsFromURL`.
    public static func fontFamilyNames(at url: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FontManagerError.fontFileMissing(url)
        }
        guard let cfDescriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL),
              let descriptors = cfDescriptors as? [CTFontDescriptor],
              !descriptors.isEmpty
        else {
            throw FontManagerError.unreadableFontFile(url)
        }
        var families: [String] = []
        for descriptor in descriptors {
            if let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
               !families.contains(name)
            {
                families.append(name)
            }
        }
        return families
    }

    /// Validates that `url` is a readable TrueType/OpenType font whose CoreText family name matches
    /// `kind.expectedFamilyName` (`SDK_JP_Web` or `SDK_SC_Web`).
    public static func validateFontFile(at url: URL, expectedKind kind: GameFontKind) throws {
        let families = try fontFamilyNames(at: url)
        guard families.contains(kind.expectedFamilyName) else {
            throw FontManagerError.fontFamilyMismatch(
                url: url,
                expected: kind.expectedFamilyName,
                actual: families
            )
        }
    }

    /// Verifies that a source directory is strictly anchored beneath `GenshinImpact_Data` or
    /// `YuanShen_Data` (rejecting HSR, ZZZ, Petit Planet, or arbitrary folders).
    public static func isAnchoredGenshinFontDirectory(_ fontDirectory: URL) -> Bool {
        let components = CharlotteFileOps.canonicalURL(for: fontDirectory).pathComponents
        guard components.count >= 5 else { return false }
        let tail = Array(components.suffix(5))
        let dataFolder = tail[0]
        let expectedSubpath = ["StreamingAssets", "MiHoYoSDKRes", "HttpServerResources", "font"]
        return (dataFolder == GameRegion.global.dataDirectoryName || dataFolder == GameRegion.cn.dataDirectoryName)
            && Array(tail[1...4]) == expectedSubpath
    }

    /// Returns currently cached fonts that pass CoreText family validation.
    public func validatedCachedFonts() -> [GameFontKind: URL] {
        var valid: [GameFontKind: URL] = [:]
        for kind in GameFontKind.allCases {
            let url = cachedFontURL(for: kind)
            if (try? Self.validateFontFile(at: url, expectedKind: kind)) != nil {
                valid[kind] = url
            }
        }
        return valid
    }

    /// Ensures official Genshin Impact fonts are cached in `paths.fontsDirectory`, discovering
    /// installations via `WineGameDiscovery` (or using explicitly provided installs), verifying
    /// CoreText family names (`SDK_JP_Web` / `SDK_SC_Web`), and atomically copying missing fonts.
    public func ensureFontsCached(
        from installs: [DiscoveredGameInstall]? = nil
    ) -> FontSyncResult {
        var cached = validatedCachedFonts()
        var newlyCopied: Set<GameFontKind> = []
        var rejected: [GameFontKind: FontManagerError] = [:]

        let missingInitially = Set(GameFontKind.allCases).subtracting(cached.keys)
        if missingInitially.isEmpty {
            return FontSyncResult(
                cachedFonts: cached,
                newlyCopied: [],
                missing: [],
                rejectedSources: [:]
            )
        }

        let discoveredInstalls = installs ?? gameDiscovery.discoverInstalls()
        for install in discoveredInstalls {
            guard let sourceFontDir = install.fontDirectory,
                  Self.isAnchoredGenshinFontDirectory(sourceFontDir)
            else {
                continue
            }

            for kind in GameFontKind.allCases where cached[kind] == nil {
                let sourceURL = sourceFontDir.appendingPathComponent(kind.fileName, isDirectory: false)
                do {
                    try Self.validateFontFile(at: sourceURL, expectedKind: kind)
                    let destURL = cachedFontURL(for: kind)
                    try CharlotteFileOps.copyAtomically(from: sourceURL, to: destURL)
                    cached[kind] = destURL
                    newlyCopied.insert(kind)
                    rejected.removeValue(forKey: kind)
                } catch let error as FontManagerError {
                    rejected[kind] = error
                } catch {
                    rejected[kind] = .copyFailed(
                        source: sourceURL,
                        destination: cachedFontURL(for: kind),
                        message: error.localizedDescription
                    )
                }
            }

            if cached.count == GameFontKind.allCases.count {
                break
            }
        }

        let remainingMissing = Set(GameFontKind.allCases).subtracting(cached.keys)
        return FontSyncResult(
            cachedFonts: cached,
            newlyCopied: newlyCopied,
            missing: remainingMissing,
            rejectedSources: rejected
        )
    }

    /// Validates and atomically installs a single font file from a user-selected file or folder,
    /// requiring CoreText family name validation (`SDK_JP_Web` / `SDK_SC_Web`).
    @discardableResult
    public func installFont(at sourceURL: URL, as kind: GameFontKind) throws -> URL {
        try Self.validateFontFile(at: sourceURL, expectedKind: kind)
        let destURL = cachedFontURL(for: kind)
        do {
            try CharlotteFileOps.copyAtomically(from: sourceURL, to: destURL)
        } catch {
            throw FontManagerError.copyFailed(
                source: sourceURL,
                destination: destURL,
                message: error.localizedDescription
            )
        }
        return destURL
    }
}
