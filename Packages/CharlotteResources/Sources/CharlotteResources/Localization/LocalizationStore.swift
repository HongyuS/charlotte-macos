import Foundation
import os

/// All 8 supported UI/CLI locales matching upstream `The-Steambird/charlotte` v3.0.2 & `MonsieurVerite`.
public enum SupportedLocale: String, Sendable, CaseIterable, Codable, Hashable {
    case enUS = "en-US"
    case esES = "es-ES"
    case jaJP = "ja-JP"
    case koKR = "ko-KR"
    case ptPT = "pt-PT"
    case ruRU = "ru-RU"
    case zhCN = "zh-CN"
    case zhTW = "zh-TW"

    /// Native display name shown in the language switcher menu.
    public var nativeDisplayName: String {
        switch self {
        case .enUS: "English (US)"
        case .esES: "Español"
        case .jaJP: "日本語"
        case .koKR: "한국어"
        case .ptPT: "Português"
        case .ruRU: "Русский"
        case .zhCN: "简体中文"
        case .zhTW: "繁體中文"
        }
    }
}

/// Separate upstream localization domains so CLI and GUI keys with identical names
/// (e.g. `STAGE_DEMUX`, `STAGE_SUBTITLES`, `CAPTURE_NEEDS_ADMIN`) stay cleanly isolated.
public enum LocalizationDomain: String, Sendable, CaseIterable, Hashable {
    case cli
    case gui
}

public extension Notification.Name {
    /// Posted on `NotificationCenter.default` whenever a `LocalizationStore` switches its active locale.
    static let charlotteLocaleDidChange = Notification.Name("CharlotteResources.LocalizationStore.localeDidChange")
}

/// Thread-safe 8-locale string store with upstream `v3.0.2` Crowdin tables, clean macOS overrides,
/// BCP-47 lineage fallback (`zh-Hans` -> `zh-CN`, `zh-Hant` -> `zh-TW`), `en-US` gap filling,
/// single-pass regex `{placeholder}` substitution, and live language switching notifications.
public final class LocalizationStore: @unchecked Sendable {
    /// Notification `userInfo` key carrying the new `SupportedLocale`.
    public static let localeUserInfoKey = "locale"

    private static let placeholderRegex = try! NSRegularExpression(pattern: #"\{([a-z][a-z0-9_]*)\}"#)

    private static let chineseScripts: [String: String] = [
        "zh-cn": "zh-hans",
        "zh-sg": "zh-hans",
        "zh-tw": "zh-hant",
        "zh-hk": "zh-hant",
        "zh-mo": "zh-hant",
    ]

    private struct State {
        var locale: SupportedLocale
        var cliTable: [String: String]
        var guiTable: [String: String]
        var continuations: [UUID: AsyncStream<SupportedLocale>.Continuation] = [:]
    }

    private let baseCLI: [SupportedLocale: [String: String]]
    private let baseGUI: [SupportedLocale: [String: String]]
    private let overridesCLI: [SupportedLocale: [String: String]]
    private let overridesGUI: [SupportedLocale: [String: String]]
    private let applyMacOSOverrides: Bool
    private let state: OSAllocatedUnfairLock<State>

    /// Creates a `LocalizationStore` loaded from `Bundle.module` resources.
    ///
    /// - Parameters:
    ///   - initialLocale: Explicit starting locale. If `nil`, resolves `CHARLOTTE_LANG` env var
    ///     or `preferredLanguages` (defaulting to `Locale.preferredLanguages`).
    ///   - preferredLanguages: Ordered BCP-47 language preferences used when `initialLocale == nil`.
    ///   - environment: Process environment inspected for `CHARLOTTE_LANG`.
    ///   - applyMacOSOverrides: When `true` (default), overlays `macos-overrides/` on top of upstream JSONs.
    public convenience init(
        initialLocale: SupportedLocale? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        applyMacOSOverrides: Bool = true
    ) {
        let loaded = Self.loadBundledTables()
        let resolved: SupportedLocale
        if let initialLocale {
            resolved = initialLocale
        } else if let envLang = environment["CHARLOTTE_LANG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envLang.isEmpty,
                  let matched = Self.closestLocale(for: envLang)
        {
            resolved = matched
        } else {
            resolved = Self.resolvePreferredLocale(from: preferredLanguages)
        }

        self.init(
            initialLocale: resolved,
            baseCLI: loaded.baseCLI,
            baseGUI: loaded.baseGUI,
            overridesCLI: loaded.overridesCLI,
            overridesGUI: loaded.overridesGUI,
            applyMacOSOverrides: applyMacOSOverrides
        )
    }

    /// Designated initializer supporting injected tables for unit tests (e.g. gap-filling tests).
    public init(
        initialLocale: SupportedLocale,
        baseCLI: [SupportedLocale: [String: String]],
        baseGUI: [SupportedLocale: [String: String]],
        overridesCLI: [SupportedLocale: [String: String]] = [:],
        overridesGUI: [SupportedLocale: [String: String]] = [:],
        applyMacOSOverrides: Bool = true
    ) {
        self.baseCLI = baseCLI
        self.baseGUI = baseGUI
        self.overridesCLI = overridesCLI
        self.overridesGUI = overridesGUI
        self.applyMacOSOverrides = applyMacOSOverrides

        let initialCLI = Self.buildResolvedTable(
            locale: initialLocale,
            base: baseCLI,
            overrides: overridesCLI,
            applyOverrides: applyMacOSOverrides
        )
        let initialGUI = Self.buildResolvedTable(
            locale: initialLocale,
            base: baseGUI,
            overrides: overridesGUI,
            applyOverrides: applyMacOSOverrides
        )
        self.state = OSAllocatedUnfairLock(
            initialState: State(
                locale: initialLocale,
                cliTable: initialCLI,
                guiTable: initialGUI
            )
        )
    }

    /// The currently active locale.
    public var currentLocale: SupportedLocale {
        state.withLock { $0.locale }
    }

    /// Switches the active locale immediately without restart, updating lookup tables atomically
    /// and notifying both `NotificationCenter` and `localeChanges()` observers.
    public func setLocale(_ locale: SupportedLocale) {
        let cliTable = Self.buildResolvedTable(
            locale: locale,
            base: baseCLI,
            overrides: overridesCLI,
            applyOverrides: applyMacOSOverrides
        )
        let guiTable = Self.buildResolvedTable(
            locale: locale,
            base: baseGUI,
            overrides: overridesGUI,
            applyOverrides: applyMacOSOverrides
        )

        let observers: [AsyncStream<SupportedLocale>.Continuation]? = state.withLock { s in
            guard s.locale != locale else { return nil }
            s.locale = locale
            s.cliTable = cliTable
            s.guiTable = guiTable
            return Array(s.continuations.values)
        }

        guard let observers else { return }
        for continuation in observers {
            continuation.yield(locale)
        }
        NotificationCenter.default.post(
            name: .charlotteLocaleDidChange,
            object: self,
            userInfo: [Self.localeUserInfoKey: locale]
        )
    }

    /// Returns an `AsyncStream` emitting each subsequent locale change.
    public func localeChanges() -> AsyncStream<SupportedLocale> {
        let id = UUID()
        return AsyncStream { continuation in
            state.withLock { s in
                s.continuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.state.withLock { s in
                    s.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    /// Translates `key` in `domain` (`cli` or `gui`) using the currently active locale and
    /// single-pass regex `{placeholder}` substitution.
    public func translate(
        _ key: String,
        domain: LocalizationDomain = .gui,
        values: [String: String] = [:]
    ) -> String {
        let template = state.withLock { s -> String? in
            switch domain {
            case .cli: s.cliTable[key]
            case .gui: s.guiTable[key]
            }
        }
        guard let template else {
            return key
        }
        if values.isEmpty {
            return template
        }
        return Self.substitutePlaceholders(in: template, values: values)
    }

    /// Convenience translation helper for CLI strings.
    public func cli(_ key: String, values: [String: String] = [:]) -> String {
        translate(key, domain: .cli, values: values)
    }

    /// Convenience translation helper for GUI strings.
    public func gui(_ key: String, values: [String: String] = [:]) -> String {
        translate(key, domain: .gui, values: values)
    }

    /// Returns a snapshot of the complete resolved table for a given domain and locale.
    public func resolvedTable(for domain: LocalizationDomain, locale: SupportedLocale? = nil) -> [String: String] {
        let targetLocale = locale ?? currentLocale
        switch domain {
        case .cli:
            return Self.buildResolvedTable(
                locale: targetLocale,
                base: baseCLI,
                overrides: overridesCLI,
                applyOverrides: applyMacOSOverrides
            )
        case .gui:
            return Self.buildResolvedTable(
                locale: targetLocale,
                base: baseGUI,
                overrides: overridesGUI,
                applyOverrides: applyMacOSOverrides
            )
        }
    }

    /// Returns the raw bundled upstream table (without macOS overrides) for verification and auditing.
    public static func rawBundledTable(
        domain: LocalizationDomain,
        locale: SupportedLocale
    ) -> [String: String]? {
        loadJSON(subpath: "Locales/\(domain.rawValue)/\(locale.rawValue).json")
    }

    /// Returns the raw bundled macOS override table for verification and auditing.
    public static func rawMacOSOverridesTable(
        domain: LocalizationDomain,
        locale: SupportedLocale
    ) -> [String: String]? {
        loadJSON(subpath: "Locales/macos-overrides/\(domain.rawValue)/\(locale.rawValue).json")
    }

    // MARK: - Single-Pass Regex Placeholder Substitution

    /// Substitutes `{name}` tokens in a single left-to-right pass.
    ///
    /// Values inserted for one placeholder are NEVER re-scanned for additional `{...}` tokens,
    /// and unknown placeholders or dotted expressions (e.g. `{error.__class__}`) are preserved verbatim.
    public static func substitutePlaceholders(in template: String, values: [String: String]) -> String {
        let ns = template as NSString
        let matches = placeholderRegex.matches(
            in: template,
            range: NSRange(location: 0, length: ns.length)
        )
        guard !matches.isEmpty else {
            return template
        }

        var output = ""
        output.reserveCapacity(template.count)
        var cursor = 0

        for match in matches {
            let fullRange = match.range
            let nameRange = match.range(at: 1)
            if fullRange.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let name = ns.substring(with: nameRange)
            if let replacement = values[name] {
                output += replacement
            } else {
                output += ns.substring(with: fullRange)
            }
            cursor = fullRange.location + fullRange.length
        }

        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    /// Extracts the set of `{placeholder}` names present in `text`.
    public static func placeholderNames(in text: String) -> Set<String> {
        let ns = text as NSString
        let matches = placeholderRegex.matches(
            in: text,
            range: NSRange(location: 0, length: ns.length)
        )
        return Set(matches.map { ns.substring(with: $0.range(at: 1)) })
    }

    // MARK: - BCP-47 Lineage Matching

    /// Computes BCP-47 fallback lineage matching upstream `utils/strings.py:lineage()` with
    /// macOS underscore normalization (`zh_CN` -> `zh-cn`) and Chinese script mapping.
    public static func lineage(of language: String) -> [String] {
        let normalized = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        guard !normalized.isEmpty else { return [] }

        var parts = normalized.split(separator: "-").map(String.init)
        var names: [String] = []
        while !parts.isEmpty {
            names.append(parts.joined(separator: "-"))
            parts.removeLast()
        }
        if let first = names.first, let script = chineseScripts[first], !names.contains(script) {
            names.insert(script, at: 1)
        }
        return names
    }

    /// Finds the closest matching language tag from `available` using BCP-47 lineage order.
    public static func closestLanguage(requested: String, available: [String]) -> String? {
        let requestedLineage = lineage(of: requested)
        guard !requestedLineage.isEmpty else { return nil }

        let availableLineages = available.map { ($0, Set(lineage(of: $0))) }
        for wanted in requestedLineage {
            for (candidate, candidateLineage) in availableLineages {
                if candidateLineage.contains(wanted) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Matches a single requested BCP-47 tag to one of the 8 `SupportedLocale`s.
    public static func closestLocale(for requested: String) -> SupportedLocale? {
        let available = SupportedLocale.allCases.map(\.rawValue)
        guard let matched = closestLanguage(requested: requested, available: available) else {
            return nil
        }
        return SupportedLocale(rawValue: matched)
    }

    /// Resolves the best `SupportedLocale` from an ordered list such as `Locale.preferredLanguages`,
    /// defaulting to `.enUS`.
    public static func resolvePreferredLocale(from preferredLanguages: [String]) -> SupportedLocale {
        for language in preferredLanguages {
            if let matched = closestLocale(for: language) {
                return matched
            }
        }
        return .enUS
    }

    // MARK: - Private Resource Loading & Table Resolution

    private struct BundledTables {
        let baseCLI: [SupportedLocale: [String: String]]
        let baseGUI: [SupportedLocale: [String: String]]
        let overridesCLI: [SupportedLocale: [String: String]]
        let overridesGUI: [SupportedLocale: [String: String]]
    }

    private static func loadBundledTables() -> BundledTables {
        var baseCLI: [SupportedLocale: [String: String]] = [:]
        var baseGUI: [SupportedLocale: [String: String]] = [:]
        var overridesCLI: [SupportedLocale: [String: String]] = [:]
        var overridesGUI: [SupportedLocale: [String: String]] = [:]

        for locale in SupportedLocale.allCases {
            baseCLI[locale] = rawBundledTable(domain: .cli, locale: locale) ?? [:]
            baseGUI[locale] = rawBundledTable(domain: .gui, locale: locale) ?? [:]
            overridesCLI[locale] = rawMacOSOverridesTable(domain: .cli, locale: locale) ?? [:]
            overridesGUI[locale] = rawMacOSOverridesTable(domain: .gui, locale: locale) ?? [:]
        }

        return BundledTables(
            baseCLI: baseCLI,
            baseGUI: baseGUI,
            overridesCLI: overridesCLI,
            overridesGUI: overridesGUI
        )
    }

    private static func loadJSON(subpath: String) -> [String: String]? {
        guard let root = Bundle.module.resourceURL?.appendingPathComponent("Resources", isDirectory: true) else {
            return nil
        }
        let url = root.appendingPathComponent(subpath, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    private static func buildResolvedTable(
        locale: SupportedLocale,
        base: [SupportedLocale: [String: String]],
        overrides: [SupportedLocale: [String: String]],
        applyOverrides: Bool
    ) -> [String: String] {
        let englishBase = base[.enUS] ?? [:]
        let englishOverrides = applyOverrides ? (overrides[.enUS] ?? [:]) : [:]
        let localizedBase = base[locale] ?? [:]
        let localizedOverrides = applyOverrides ? (overrides[locale] ?? [:]) : [:]

        var allKeys = Set(englishBase.keys)
        allKeys.formUnion(englishOverrides.keys)

        var resolved: [String: String] = [:]
        resolved.reserveCapacity(allKeys.count)

        for key in allKeys {
            let englishValue = nonEmpty(englishOverrides[key]) ?? englishBase[key] ?? ""
            if locale == .enUS {
                resolved[key] = englishValue
            } else if applyOverrides, nonEmpty(englishOverrides[key]) != nil {
                // When macOS overrides changed the meaning of an English string, prefer the localized
                // macOS override and fall back to English override rather than stale Windows base text.
                resolved[key] = nonEmpty(localizedOverrides[key]) ?? englishValue
            } else {
                resolved[key] = nonEmpty(localizedOverrides[key])
                    ?? nonEmpty(localizedBase[key])
                    ?? englishValue
            }
        }

        return resolved
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
