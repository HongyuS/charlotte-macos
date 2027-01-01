// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import Foundation

/// Parsed semantic version tag for `charlotte-macos` app releases (`^v?\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$`).
public struct AppReleaseVersion: Sendable, Equatable, Hashable, Comparable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    /// Canonical version text without any leading `v` prefix (e.g. `"3.0.2"` or `"3.1.0-beta.1"`).
    public var normalizedString: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : "\(core)-\(prerelease.joined(separator: "."))"
    }

    /// SemVer 2.0.0 precedence comparison.
    public static func < (lhs: AppReleaseVersion, rhs: AppReleaseVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release has higher precedence than any pre-release with the same major.minor.patch.
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<count {
            let a = lhs.prerelease[index]
            let b = rhs.prerelease[index]
            if a == b { continue }
            let aNum = Int(a)
            let bNum = Int(b)
            switch (aNum, bNum) {
            case let (lhsInt?, rhsInt?):
                return lhsInt < rhsInt
            case (_?, nil):
                // Numeric identifiers always have lower precedence than non-numeric identifiers.
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Outcome of querying GitHub Releases for `HongyuS/charlotte-macos`.
public enum UpdateCheckResult: Sendable, Equatable {
    case upToDate(currentVersion: String)
    case noPublishedReleases(currentVersion: String)
    case updateAvailable(latest: GitHubRelease, currentVersion: String)
    case failed(message: String)
}

/// Native macOS update checker querying GitHub Releases for `HongyuS/charlotte-macos`.
///
/// Strictly filters to app semver tags (`^v?\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$`), ignoring
/// non-app dependency or CI tags such as `deps-2026.12.31`.
public enum UpdateChecker {
    public static let repositoryURL = URL(string: "https://github.com/HongyuS/charlotte-macos")!
    public static let releasesPageURL = URL(string: "https://github.com/HongyuS/charlotte-macos/releases")!
    public static let releasesEndpoint = URL(
        string: "https://api.github.com/repos/HongyuS/charlotte-macos/releases?per_page=20"
    )!

    private static let appReleaseTagRegex = try! NSRegularExpression(
        pattern: #"^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$"#
    )

    /// Returns the running bundle's `CFBundleShortVersionString`, falling back to `CharlotteVersion.current`.
    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        if let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return CharlotteVersion.current
    }

    /// Parses a valid app release semver tag (`v3.0.2`, `3.1.0-beta.1`) or returns `nil`
    /// for non-app tags (e.g. `deps-2026.12.31`, `nightly`, `v3.0`).
    public static func parseAppReleaseTag(_ rawTag: String) -> AppReleaseVersion? {
        let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ns = trimmed as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let match = appReleaseTagRegex.firstMatch(in: trimmed, range: fullRange),
              match.numberOfRanges >= 4 else {
            return nil
        }

        let majorStr = ns.substring(with: match.range(at: 1))
        let minorStr = ns.substring(with: match.range(at: 2))
        let patchStr = ns.substring(with: match.range(at: 3))
        guard let major = Int(majorStr),
              let minor = Int(minorStr),
              let patch = Int(patchStr) else {
            return nil
        }

        var prerelease: [String] = []
        if match.numberOfRanges >= 5 {
            let preRange = match.range(at: 4)
            if preRange.location != NSNotFound, preRange.length > 0 {
                let rawPre = ns.substring(with: preRange)
                let identifiers = rawPre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                if identifiers.contains(where: \.isEmpty) {
                    return nil
                }
                prerelease = identifiers
            }
        }

        return AppReleaseVersion(major: major, minor: minor, patch: patch, prerelease: prerelease)
    }

    /// Returns `true` iff `candidateTag` parses as a valid app semver release strictly newer than `currentVersion`.
    public static func isNewerVersion(_ candidateTag: String, than currentVersion: String) -> Bool {
        guard let candidate = parseAppReleaseTag(candidateTag),
              let current = parseAppReleaseTag(currentVersion) else {
            return false
        }
        return candidate > current
    }

    /// Filters out drafts and non-app tags (such as `deps-*`) and returns app releases sorted newest-first.
    public static func filterAndSortAppReleases(_ releases: [GitHubRelease]) -> [GitHubRelease] {
        releases.compactMap { release -> (GitHubRelease, AppReleaseVersion)? in
            guard !release.draft,
                  let parsed = parseAppReleaseTag(release.tagName) else {
                return nil
            }
            return (release, parsed)
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 {
                return lhs.1 > rhs.1
            }
            return (lhs.0.publishedAt ?? "") > (rhs.0.publishedAt ?? "")
        }
        .map(\.0)
    }

    /// Evaluates a fetched list of GitHub releases against `currentVersion`.
    public static func evaluateReleases(
        _ releases: [GitHubRelease],
        currentVersion: String = currentAppVersion()
    ) -> UpdateCheckResult {
        let appReleases = filterAndSortAppReleases(releases)
        guard let latest = appReleases.first else {
            return .noPublishedReleases(currentVersion: currentVersion)
        }
        if isNewerVersion(latest.tagName, than: currentVersion) {
            return .updateAvailable(latest: latest, currentVersion: currentVersion)
        }
        return .upToDate(currentVersion: currentVersion)
    }

    /// Fetches raw releases from the `HongyuS/charlotte-macos` GitHub Releases API.
    public static func fetchReleases(
        session: URLSession = .shared,
        currentVersion: String = currentAppVersion(),
        timeoutInterval: TimeInterval = 15
    ) async throws -> [GitHubRelease] {
        var request = URLRequest(url: releasesEndpoint, timeoutInterval: timeoutInterval)
        request.setValue("Charlotte-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw NSError(
                domain: "CharlotteUpdateChecker",
                code: http.statusCode,
                userInfo: [
                    NSLocalizedDescriptionKey: HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                ]
            )
        }
        return try JSONDecoder().decode([GitHubRelease].self, from: data)
    }

    /// Queries GitHub Releases and evaluates whether a newer macOS release is published.
    public static func checkForUpdates(
        session: URLSession = .shared,
        currentVersion: String = currentAppVersion()
    ) async -> UpdateCheckResult {
        do {
            let releases = try await fetchReleases(session: session, currentVersion: currentVersion)
            return evaluateReleases(releases, currentVersion: currentVersion)
        } catch is CancellationError {
            return .failed(message: URLError(.cancelled).localizedDescription)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }
}
