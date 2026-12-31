// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import Foundation

/// User-selectable macOS appearance preference (defaults to System Light/Dark Aqua).
public enum AppAppearance: String, CaseIterable, Codable, Sendable {
    case system
    case light
    case dark

    private static let defaultsKey = "charlotte.appearance"

    public static func load(from defaults: UserDefaults = .standard) -> AppAppearance {
        guard let raw = defaults.string(forKey: defaultsKey),
              let parsed = AppAppearance(rawValue: raw) else {
            return .system
        }
        return parsed
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    @MainActor
    public func apply(to application: NSApplication = .shared) {
        switch self {
        case .system:
            application.appearance = nil
        case .light:
            application.appearance = NSAppearance(named: .aqua)
        case .dark:
            application.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Semantic AppKit colors preserving Charlotte Rose identity across System Light and Dark Aqua.
@MainActor
public enum CharlotteTheme {
    /// Adaptive Charlotte Rose (`#E4A0B3` in Dark Aqua, WCAG-AA `#B83B62` in Light Aqua).
    public static var accent: NSColor {
        NSColor(named: NSColor.Name("AccentColor")) ?? NSColor(
            name: nil,
            dynamicProvider: { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                if isDark {
                    return NSColor(srgbRed: 0.894, green: 0.627, blue: 0.702, alpha: 1.0)
                } else {
                    return NSColor(srgbRed: 0.722, green: 0.231, blue: 0.384, alpha: 1.0)
                }
            }
        )
    }

    public static var success: NSColor { .systemGreen }
    public static var warning: NSColor { .systemOrange }
    public static var error: NSColor { .systemRed }
    public static var muted: NSColor { .secondaryLabelColor }

    public static func pillBackground(for tint: NSColor) -> NSColor {
        tint.withAlphaComponent(0.16)
    }
}

/// Shared formatting and version comparison utilities used across Queue & Inspector views.
public enum CharlotteFormatters {
    /// Exact byte-size formatter matching upstream `FormatSize` (`B`, `KB`, `MB`, `GB`).
    public static func formatSize(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        let value = Double(bytes)
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        let locale = Locale(identifier: "en_US_POSIX")
        if value >= gb {
            return String(format: "%.2f GB", locale: locale, value / gb)
        } else if value >= mb {
            return String(format: "%.1f MB", locale: locale, value / mb)
        } else if value >= kb {
            return String(format: "%.0f KB", locale: locale, value / kb)
        } else {
            return "\(bytes) B"
        }
    }

    /// Parses a dotted version string (e.g. `"5.3"`, `"7.1.2"`) into a lexicographically sortable tuple.
    public static func versionSortTuple(_ version: String?) -> [Int] {
        guard let version, !version.isEmpty else { return [-1] }
        let stripped = version.hasPrefix("v") || version.hasPrefix("V")
            ? String(version.dropFirst())
            : version
        let parts = stripped.split(separator: ".").compactMap { Int($0) }
        return parts.isEmpty ? [0] : parts
    }

    /// Compares two version strings numerically (`"2.8" < "5.10" < "7.3"`).
    public static func compareVersions(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        let a = versionSortTuple(lhs)
        let b = versionSortTuple(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv {
                return av < bv ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }

    /// Resolves a potentially relative output directory against `~/Movies/Charlotte` so LaunchServices
    /// working directory `/` or read-only `.app` bundles are never used as output targets.
    public static func resolvedOutputDirectory(from rawPath: String) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultBase = URL(
            fileURLWithPath: CharlotteSettings.defaultOutputDirectory(),
            isDirectory: true
        )
        guard !trimmed.isEmpty else {
            return defaultBase
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return defaultBase.appendingPathComponent(expanded, isDirectory: true).standardizedFileURL
    }
}
