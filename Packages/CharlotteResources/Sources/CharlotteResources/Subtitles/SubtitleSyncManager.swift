import CryptoKit
import Foundation

/// Errors raised while querying or syncing community subtitles from GitLab or GitHub.
public enum SubtitleSyncError: Error, Sendable, Equatable, LocalizedError {
    case httpError(statusCode: Int, url: URL)
    case unexpectedResponse(String)
    case invalidArchive(String)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let statusCode, let url):
            "Subtitle server returned HTTP \(statusCode) for \(url.absoluteString)."
        case .unexpectedResponse(let detail):
            "Unexpected response from subtitle server: \(detail)"
        case .invalidArchive(let detail):
            "Subtitle archive is invalid: \(detail)"
        case .transportError(let detail):
            "Subtitle network error: \(detail)"
        }
    }
}

/// Source used during a subtitle synchronization pass.
public enum SubtitleSyncSource: String, Sendable, Equatable {
    case gitLab
    case gitHubMirror
}

/// Progress snapshot emitted while writing or downloading subtitles.
public struct SubtitleSyncProgress: Sendable, Equatable {
    public let source: SubtitleSyncSource
    public let completedFiles: Int
    public let totalFiles: Int

    public init(source: SubtitleSyncSource, completedFiles: Int, totalFiles: Int) {
        self.source = source
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
    }
}

/// Outcome of a `SubtitleSyncManager.sync()` operation.
public enum SubtitleSyncOutcome: Sendable, Equatable {
    case upToDate(source: SubtitleSyncSource, commit: String)
    case synced(source: SubtitleSyncSource, commit: String, filesWritten: Int)
    case emptyArchive(source: SubtitleSyncSource)
    case cancelled
    case failed(gitLabError: String, gitHubError: String)
}

/// Synchronizes Genshin Impact `.srt` subtitles across all 15 languages into
/// `~/Library/Application Support/Charlotte/Subtitle/` from GitLab (`Dimbreath/animegamedata2`)
/// with automatic GitHub (`DimbreathBot/AnimeGameData`) git-blob SHA-1 incremental fallback.
public actor SubtitleSyncManager {
    public static let defaultGitLabCommitsURL = URL(
        string: "https://gitlab.com/api/v4/projects/Dimbreath%2Fanimegamedata2/repository/commits?path=Subtitle&ref_name=main&per_page=1"
    )!
    public static let defaultGitLabArchiveURL = URL(
        string: "https://gitlab.com/Dimbreath/animegamedata2/-/archive/main/animegamedata2-main.zip?path=Subtitle"
    )!
    public static let defaultGitHubMirrorRepo = "DimbreathBot/AnimeGameData"
    public static let defaultMaxConcurrentDownloads = 8

    /// Exact upstream `BASENAME_FIXES` mapping mismatched cutscene stems to Dimbreath subtitle stems.
    public static let basenameFixes: [String: String] = [
        "Cs_4131904_HaiDaoChuXian_Boy": "Cs_Activity_4001103_Summertime_Boy",
        "Cs_4131904_HaiDaoChuXian_Girl": "Cs_Activity_4001103_Summertime_Girl",
        "Cs_200211_WanYeXianVideo": "Cs_DQAQ200211_WanYeXianVideo",
        "Cs_MD_EQ4002802_WinterCampAlbedoConfront": "Cs_MD_EQ4002802_WinterCampAlbedoConfront_Boy",
    ]

    public let paths: CharlottePaths
    public let maxConcurrentDownloads: Int

    private let http: any HTTPTransport
    private let gitLabCommitsURL: URL
    private let gitLabArchiveURL: URL
    private let gitHubMirrorRepo: String

    public init(
        paths: CharlottePaths = .resolve(),
        http: any HTTPTransport = URLSessionHTTPTransport(),
        maxConcurrentDownloads: Int = SubtitleSyncManager.defaultMaxConcurrentDownloads,
        gitLabCommitsURL: URL = SubtitleSyncManager.defaultGitLabCommitsURL,
        gitLabArchiveURL: URL = SubtitleSyncManager.defaultGitLabArchiveURL,
        gitHubMirrorRepo: String = SubtitleSyncManager.defaultGitHubMirrorRepo
    ) {
        self.paths = paths
        self.http = http
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.gitLabCommitsURL = gitLabCommitsURL
        self.gitLabArchiveURL = gitLabArchiveURL
        self.gitHubMirrorRepo = gitHubMirrorRepo
    }

    // MARK: - Local Lookup & Security Helpers (Static, Synchronous)

    public static func subtitlePath(in paths: CharlottePaths, name: String, language: SubtitleLanguage) -> URL {
        subtitlePath(in: paths, name: name, languageCode: language.rawValue)
    }

    public static func subtitlePath(in paths: CharlottePaths, name: String, languageCode: String) -> URL {
        paths.subtitlesDirectory
            .appendingPathComponent(languageCode, isDirectory: true)
            .appendingPathComponent("\(name)_\(languageCode).srt", isDirectory: false)
    }

    /// Resolves a local `.srt` subtitle path for `stem` and `language`, applying `basenameFixes`
    /// and falling back from `_Boy` / `_Girl` to the shared stem when needed.
    public static func localSubtitlePath(
        in paths: CharlottePaths,
        stem: String,
        language: SubtitleLanguage
    ) -> URL? {
        localSubtitlePath(in: paths, stem: stem, languageCode: language.rawValue)
    }

    public static func localSubtitlePath(
        in paths: CharlottePaths,
        stem: String,
        languageCode: String
    ) -> URL? {
        let fixed = basenameFixes[stem] ?? stem
        let shared = stripGenderSuffix(fixed)
        let candidates = fixed == shared ? [fixed] : [fixed, shared]
        for candidate in candidates {
            let url = subtitlePath(in: paths, name: candidate, languageCode: languageCode)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    /// Returns all locally available subtitle files for `stem` across all 15 supported languages.
    public static func availableSubtitles(
        in paths: CharlottePaths,
        forStem stem: String
    ) -> [SubtitleLanguage: URL] {
        var found: [SubtitleLanguage: URL] = [:]
        for lang in SubtitleLanguage.allCases {
            if let url = localSubtitlePath(in: paths, stem: stem, language: lang) {
                found[lang] = url
            }
        }
        return found
    }

    /// Strips trailing `_Boy` then `_Girl` matching upstream `stem.removesuffix("_Boy").removesuffix("_Girl")`.
    public static func stripGenderSuffix(_ stem: String) -> String {
        var result = stem
        if result.hasSuffix("_Boy") {
            result.removeLast(4)
        }
        if result.hasSuffix("_Girl") {
            result.removeLast(5)
        }
        return result
    }

    /// Validates that a relative path belongs strictly under `Subtitle/*.srt` with zero traversal segments.
    public static func isSafeSubtitleRelativePath(_ relativePath: String) -> Bool {
        guard relativePath.hasPrefix("Subtitle/"),
              relativePath.hasSuffix(".srt"),
              !relativePath.contains("\0"),
              !relativePath.contains("\\")
        else {
            return false
        }
        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return false
            }
        }
        return true
    }

    /// Computes Git's blob object SHA-1 (`sha1("blob <size>\0" + bytes)`) used to diff against GitHub Trees API.
    public static func gitBlobSHA1(of data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func gitBlobSHA1(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return gitBlobSHA1(of: data)
    }

    // MARK: - Sync Marker (`.sync.json`)

    private struct SyncMarkerPayload: Codable {
        let commit: String
    }

    public var syncMarkerURL: URL {
        paths.subtitlesDirectory.appendingPathComponent(".sync.json", isDirectory: false)
    }

    /// Reads the last completed commit SHA from `Subtitle/.sync.json`, tolerating missing or corrupt JSON.
    public func storedCommit() -> String {
        guard let data = try? Data(contentsOf: syncMarkerURL),
              let payload = try? JSONDecoder().decode(SyncMarkerPayload.self, from: data)
        else {
            return ""
        }
        return payload.commit
    }

    public func writeCommit(_ commit: String) throws {
        let encoded = try JSONEncoder().encode(SyncMarkerPayload(commit: commit))
        try CharlotteFileOps.writeAtomically(encoded, to: syncMarkerURL)
    }

    // MARK: - Sync Orchestration (GitLab Primary -> GitHub Mirror Fallback)

    /// Mirrors upstream `Subtitle/` into `paths.subtitlesDirectory` when the upstream commit
    /// differs from `.sync.json`. Falls back to GitHub automatically when GitLab fails.
    public func sync(
        progress: (@Sendable (SubtitleSyncProgress) -> Void)? = nil
    ) async -> SubtitleSyncOutcome {
        let gitLabError: String
        do {
            return try await syncFromGitLab(progress: progress)
        } catch is CancellationError {
            return .cancelled
        } catch {
            gitLabError = error.localizedDescription
        }

        do {
            return try await syncFromGitHub(progress: progress)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(gitLabError: gitLabError, gitHubError: error.localizedDescription)
        }
    }

    // MARK: - GitLab Primary Implementation

    private struct GitLabCommitEntry: Decodable {
        let id: String
    }

    public func fetchGitLabCommit() async throws -> String {
        let data = try await fetchBytes(url: gitLabCommitsURL, timeout: 10.0)
        guard let commits = try? JSONDecoder().decode([GitLabCommitEntry].self, from: data),
              let first = commits.first,
              Self.isSafeCommitToken(first.id)
        else {
            throw SubtitleSyncError.unexpectedResponse("GitLab commits list is empty or malformed.")
        }
        return first.id
    }

    private func syncFromGitLab(
        progress: (@Sendable (SubtitleSyncProgress) -> Void)?
    ) async throws -> SubtitleSyncOutcome {
        try Task.checkCancellation()
        let commit = try await fetchGitLabCommit()
        if commit == storedCommit() {
            return .upToDate(source: .gitLab, commit: commit)
        }

        try Task.checkCancellation()
        let zipData = try await fetchBytes(url: gitLabArchiveURL, timeout: 120.0)
        let entries: [ArchiveEntry]
        do {
            entries = try ArchiveExtractor.extractZipEntries(
                from: zipData,
                skipUnsafePaths: true
            )
        } catch {
            throw SubtitleSyncError.invalidArchive(error.localizedDescription)
        }

        // GitLab wraps subpath archives as "<repo>-main-Subtitle/Subtitle/<LANG>/<file>.srt".
        var subtitleEntries: [(String, Data)] = []
        subtitleEntries.reserveCapacity(entries.count)
        for entry in entries {
            guard let slashIndex = entry.path.firstIndex(of: "/") else {
                continue
            }
            let relative = String(entry.path[entry.path.index(after: slashIndex)...])
            if Self.isSafeSubtitleRelativePath(relative) {
                subtitleEntries.append((relative, entry.data))
            }
        }

        if subtitleEntries.isEmpty {
            return .emptyArchive(source: .gitLab)
        }

        var written = 0
        let total = subtitleEntries.count
        for (relative, data) in subtitleEntries {
            if Task.isCancelled {
                return .cancelled
            }
            let target = paths.dataDirectory.appendingPathComponent(relative, isDirectory: false)
            do {
                try writeSubtitleFile(data, to: target)
            } catch {
                // On write failure, do NOT write `.sync.json` so the next run retries.
                throw SubtitleSyncError.transportError("Failed writing \(relative): \(error.localizedDescription)")
            }
            written += 1
            progress?(SubtitleSyncProgress(source: .gitLab, completedFiles: written, totalFiles: total))
        }

        try? writeCommit(commit)
        return .synced(source: .gitLab, commit: commit, filesWritten: written)
    }

    // MARK: - GitHub Mirror Fallback Implementation

    private struct GitHubCommitEntry: Decodable {
        let sha: String
    }

    private struct GitHubTreeResponse: Decodable {
        struct Entry: Decodable {
            let path: String
            let type: String
            let sha: String
        }
        let tree: [Entry]
    }

    public func fetchGitHubCommit() async throws -> String {
        guard let url = URL(
            string: "https://api.github.com/repos/\(gitHubMirrorRepo)/commits?path=Subtitle&sha=main&per_page=1"
        ) else {
            throw SubtitleSyncError.unexpectedResponse("Invalid GitHub mirror repository '\(gitHubMirrorRepo)'.")
        }
        let data = try await fetchBytes(url: url, timeout: 10.0)
        guard let commits = try? JSONDecoder().decode([GitHubCommitEntry].self, from: data),
              let first = commits.first,
              Self.isSafeCommitToken(first.sha)
        else {
            throw SubtitleSyncError.unexpectedResponse("GitHub commits list is empty or malformed.")
        }
        return first.sha
    }

    private func fetchGitHubChangedPaths(commit: String) async throws -> [String] {
        guard Self.isSafeCommitToken(commit),
              let url = URL(
                  string: "https://api.github.com/repos/\(gitHubMirrorRepo)/git/trees/\(commit):Subtitle?recursive=1"
              )
        else {
            throw SubtitleSyncError.unexpectedResponse("Invalid GitHub tree URL for commit '\(commit)'.")
        }
        let data = try await fetchBytes(url: url, timeout: 15.0)
        guard let response = try? JSONDecoder().decode(GitHubTreeResponse.self, from: data) else {
            throw SubtitleSyncError.unexpectedResponse("GitHub git tree response is malformed.")
        }

        var changed: [String] = []
        for entry in response.tree {
            let relative = "Subtitle/\(entry.path)"
            guard entry.type == "blob",
                  Self.isSafeSubtitleRelativePath(relative)
            else {
                continue
            }
            let localURL = paths.dataDirectory.appendingPathComponent(relative, isDirectory: false)
            if Self.gitBlobSHA1(at: localURL) != entry.sha {
                changed.append(relative)
            }
        }
        return changed
    }

    /// Validates that a remote commit SHA contains only safe ASCII identifier characters (no whitespace,
    /// slashes, query/fragment delimiters, or path traversal).
    internal static func isSafeCommitToken(_ token: String) -> Bool {
        guard !token.isEmpty, token.utf8.count <= 128 else { return false }
        return token.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D
                || byte == 0x5F
        }
    }

    private func syncFromGitHub(
        progress: (@Sendable (SubtitleSyncProgress) -> Void)?
    ) async throws -> SubtitleSyncOutcome {
        try Task.checkCancellation()
        let commit = try await fetchGitHubCommit()
        if commit == storedCommit() {
            return .upToDate(source: .gitHubMirror, commit: commit)
        }

        try Task.checkCancellation()
        let changed = try await fetchGitHubChangedPaths(commit: commit)
        if changed.isEmpty {
            try? writeCommit(commit)
            return .synced(source: .gitHubMirror, commit: commit, filesWritten: 0)
        }

        let total = changed.count
        var completed = 0
        var nextIndex = 0
        let concurrency = min(maxConcurrentDownloads, total)
        let repo = gitHubMirrorRepo
        let transport = http
        let dataRoot = paths.dataDirectory

        let wasCancelled = try await withThrowingTaskGroup(of: (String, Data).self) { group -> Bool in
            func enqueueNext() -> Bool {
                guard nextIndex < total, !Task.isCancelled else { return false }
                let relative = changed[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    guard let url = URL(string: "https://raw.githubusercontent.com/\(repo)/\(commit)/\(relative)") else {
                        throw SubtitleSyncError.unexpectedResponse("Invalid GitHub raw URL for \(relative)")
                    }
                    let response = try await transport.get(url: url, headers: [:], timeout: 15.0)
                    guard response.statusCode == 200 else {
                        throw SubtitleSyncError.httpError(statusCode: response.statusCode, url: url)
                    }
                    return (relative, response.data)
                }
                return true
            }

            for _ in 0..<concurrency {
                _ = enqueueNext()
            }

            while let result = try await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return true
                }
                let (relative, data) = result
                let target = dataRoot.appendingPathComponent(relative, isDirectory: false)
                try writeSubtitleFile(data, to: target)
                completed += 1
                progress?(SubtitleSyncProgress(source: .gitHubMirror, completedFiles: completed, totalFiles: total))
                _ = enqueueNext()
            }

            return Task.isCancelled
        }

        if wasCancelled {
            return .cancelled
        }

        try? writeCommit(commit)
        return .synced(source: .gitHubMirror, commit: commit, filesWritten: completed)
    }

    // MARK: - Private IO & HTTP Helpers

    private func fetchBytes(url: URL, timeout: TimeInterval) async throws -> Data {
        let response: HTTPResponse
        do {
            response = try await http.get(url: url, headers: [:], timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SubtitleSyncError.transportError(error.localizedDescription)
        }
        guard response.statusCode == 200 else {
            throw SubtitleSyncError.httpError(statusCode: response.statusCode, url: url)
        }
        return response.data
    }

    private func writeSubtitleFile(_ data: Data, to destinationURL: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: destinationURL.path, isDirectory: &isDir), isDir.boolValue {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(EISDIR),
                userInfo: [NSLocalizedDescriptionKey: "Destination path is a directory: \(destinationURL.path)"]
            )
        }
        try CharlotteFileOps.writeAtomically(data, to: destinationURL)
    }
}
