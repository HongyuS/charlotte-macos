// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import Foundation

/// Persisted application preferences stored at `~/Library/Application Support/Charlotte/settings.json`.
public struct CharlotteSettings: Sendable, Equatable, Codable {
    public var sourceDirectories: [String]
    /// User-added Genshin Impact game directories persisted across launches.
    public var manualGameDirectories: [String]
    public var outputDirectory: String
    public var checkForUpdatesOnStartup: Bool
    public var warnAboutMissingFonts: Bool
    public var captureNewKeysOnly: Bool
    public var language: SupportedLocale
    public var options: RunOptions
    /// Fingerprint of the encode defaults under which `options` was saved.
    public var encodeDefaults: String?

    /// Canonical macOS default output directory (`~/Movies/Charlotte`).
    public static func defaultOutputDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        homeDirectory
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("Charlotte", isDirectory: true)
            .path
    }

    public init(
        sourceDirectories: [String] = [],
        manualGameDirectories: [String] = [],
        outputDirectory: String = CharlotteSettings.defaultOutputDirectory(),
        checkForUpdatesOnStartup: Bool = true,
        warnAboutMissingFonts: Bool = true,
        captureNewKeysOnly: Bool = true,
        language: SupportedLocale = .enUS,
        options: RunOptions = RunOptions(),
        encodeDefaults: String? = RunOptions.encodeDefaultsFingerprint
    ) {
        self.sourceDirectories = sourceDirectories
        self.manualGameDirectories = manualGameDirectories
        self.outputDirectory = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultOutputDirectory()
            : outputDirectory
        self.checkForUpdatesOnStartup = checkForUpdatesOnStartup
        self.warnAboutMissingFonts = warnAboutMissingFonts
        self.captureNewKeysOnly = captureNewKeysOnly
        self.language = language
        self.options = options
        self.encodeDefaults = encodeDefaults
    }

    /// Drops saved encode overrides (`crf`, `preset`, `x265Params`) when `encodeDefaults` does not
    /// match the current `RunOptions.encodeDefaultsFingerprint`, matching upstream `Settings.cs`.
    ///
    /// - Returns: `true` if stale encode options were reset.
    @discardableResult
    public mutating func dropStaleEncodeOptions() -> Bool {
        if encodeDefaults == RunOptions.encodeDefaultsFingerprint {
            return false
        }
        options.crf = nil
        options.preset = nil
        options.x265Params = nil
        encodeDefaults = RunOptions.encodeDefaultsFingerprint
        return true
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case sourceDirectories
        case sourceDirectory // Legacy read-only migration key; never encoded.
        case manualGameDirectories
        case outputDirectory
        case checkForUpdatesOnStartup
        case warnAboutMissingFonts
        case captureNewKeysOnly
        case language
        case options
        case encodeDefaults
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let sourceDirectories: [String]
        if let list = try? container.decodeIfPresent([String].self, forKey: .sourceDirectories) {
            sourceDirectories = list
        } else if let legacy = try? container.decodeIfPresent(String.self, forKey: .sourceDirectory),
                  !legacy.isEmpty {
            sourceDirectories = [legacy]
        } else {
            sourceDirectories = []
        }

        let manualGameDirectories = (try? container.decodeIfPresent([String].self, forKey: .manualGameDirectories)) ?? []

        let rawOutput = try? container.decodeIfPresent(String.self, forKey: .outputDirectory)
        let outputDirectory: String
        if let rawOutput, !rawOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outputDirectory = rawOutput
        } else {
            outputDirectory = Self.defaultOutputDirectory()
        }

        let checkForUpdates = (try? container.decodeIfPresent(Bool.self, forKey: .checkForUpdatesOnStartup)) ?? true
        let warnFonts = (try? container.decodeIfPresent(Bool.self, forKey: .warnAboutMissingFonts)) ?? true
        let captureNewOnly = (try? container.decodeIfPresent(Bool.self, forKey: .captureNewKeysOnly)) ?? true

        let language: SupportedLocale
        if let rawLang = try? container.decodeIfPresent(String.self, forKey: .language),
           let parsed = SupportedLocale(rawValue: rawLang) {
            language = parsed
        } else {
            language = .enUS
        }

        let options = (try? container.decodeIfPresent(RunOptions.self, forKey: .options)) ?? RunOptions()
        // Explicitly nil when omitted from JSON so older files trigger dropStaleEncodeOptions().
        let encodeDefaults = try? container.decodeIfPresent(String.self, forKey: .encodeDefaults)

        self.sourceDirectories = sourceDirectories
        self.manualGameDirectories = manualGameDirectories
        self.outputDirectory = outputDirectory
        self.checkForUpdatesOnStartup = checkForUpdates
        self.warnAboutMissingFonts = warnFonts
        self.captureNewKeysOnly = captureNewOnly
        self.language = language
        self.options = options
        self.encodeDefaults = encodeDefaults
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceDirectories, forKey: .sourceDirectories)
        try container.encode(manualGameDirectories, forKey: .manualGameDirectories)
        try container.encode(outputDirectory, forKey: .outputDirectory)
        try container.encode(checkForUpdatesOnStartup, forKey: .checkForUpdatesOnStartup)
        try container.encode(warnAboutMissingFonts, forKey: .warnAboutMissingFonts)
        try container.encode(captureNewKeysOnly, forKey: .captureNewKeysOnly)
        try container.encode(language, forKey: .language)
        try container.encode(options, forKey: .options)
        try container.encodeIfPresent(encodeDefaults, forKey: .encodeDefaults)
    }
}

/// Outcome of loading `settings.json` via ``SettingsStore``.
public struct SettingsLoadResult: Sendable, Equatable {
    public let settings: CharlotteSettings
    /// Non-nil when the file existed on disk but could not be read or decoded.
    public let loadError: String?
    /// `true` when an older or mismatched `encodeDefaults` fingerprint triggered an automatic reset.
    public let didResetEncodeOptions: Bool

    public init(
        settings: CharlotteSettings,
        loadError: String? = nil,
        didResetEncodeOptions: Bool = false
    ) {
        self.settings = settings
        self.loadError = loadError
        self.didResetEncodeOptions = didResetEncodeOptions
    }
}

/// Atomic JSON persistence store for ``CharlotteSettings``.
public struct SettingsStore: Sendable {
    public let fileURL: URL

    public init(paths: CharlottePaths = .resolve()) {
        self.fileURL = paths.settingsFileURL
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Loads settings from disk, falling back to defaults cleanly if missing or unreadable.
    public func load() -> SettingsLoadResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return SettingsLoadResult(settings: CharlotteSettings())
        }

        do {
            let data = try Data(contentsOf: fileURL)
            // Enforce root JSON object so arrays/primitives report a load failure cleanly.
            let raw = try JSONSerialization.jsonObject(with: data, options: [])
            guard raw is [String: Any] else {
                return SettingsLoadResult(
                    settings: CharlotteSettings(),
                    loadError: "Settings file \(fileURL.path) root must be a JSON object."
                )
            }
            var settings = try JSONDecoder().decode(CharlotteSettings.self, from: data)
            let didReset = settings.dropStaleEncodeOptions()
            return SettingsLoadResult(
                settings: settings,
                loadError: nil,
                didResetEncodeOptions: didReset
            )
        } catch {
            return SettingsLoadResult(
                settings: CharlotteSettings(),
                loadError: "Could not read settings at \(fileURL.path): \(error.localizedDescription)"
            )
        }
    }

    /// Atomically persists `settings` as pretty-printed JSON.
    public func save(_ settings: CharlotteSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        try CharlotteFileOps.writeAtomically(data, to: fileURL)
    }
}
