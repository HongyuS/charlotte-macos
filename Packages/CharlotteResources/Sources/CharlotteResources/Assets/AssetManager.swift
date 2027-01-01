import CryptoKit
import Foundation
import os

/// Lightweight bundled metadata manifest describing upstream `cards/data/*` files
/// (filenames, byte sizes, SHA-256 digests, and the 8 supported card cutscene stems — ZERO game data).
public struct CardsManifest: Sendable, Equatable, Codable {
    public struct FileEntry: Sendable, Equatable, Codable {
        public let path: String
        public let size: Int
        public let sha256: String

        public init(path: String, size: Int, sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    public let schemaVersion: Int
    public let upstreamRepo: String
    public let upstreamCommit: String
    public let archiveURL: String
    public let rawBaseURL: String
    public let supportedStems: [String]
    public let totalBytes: Int
    public let files: [FileEntry]

    public init(
        schemaVersion: Int = 1,
        upstreamRepo: String,
        upstreamCommit: String,
        archiveURL: String,
        rawBaseURL: String,
        supportedStems: [String],
        totalBytes: Int,
        files: [FileEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.upstreamRepo = upstreamRepo
        self.upstreamCommit = upstreamCommit
        self.archiveURL = archiveURL
        self.rawBaseURL = rawBaseURL
        self.supportedStems = supportedStems
        self.totalBytes = totalBytes
        self.files = files
    }

    /// Loads the bundled `Resources/Manifests/cards-manifest.json` from `Bundle.module`.
    public static func loadBundled() throws -> CardsManifest {
        guard let url = Bundle.module.resourceURL?
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("Manifests", isDirectory: true)
            .appendingPathComponent("cards-manifest.json", isDirectory: false)
        else {
            throw AssetManagerError.bundledManifestMissing
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CardsManifest.self, from: data)
    }

    /// Returns the subset of queued cutscene stems that have an animated name card.
    ///
    /// Strips trailing `_Boy` / `_Girl` matching upstream `cards/card.py:find_card()`.
    public func matchingCardStems(forStems stems: [String]) -> [String] {
        let supported = Set(supportedStems)
        var matched: [String] = []
        var seen = Set<String>()
        for stem in stems {
            let shared = SubtitleSyncManager.stripGenderSuffix(stem)
            if supported.contains(shared), seen.insert(shared).inserted {
                matched.append(shared)
            }
        }
        return matched
    }

    /// Instant pre-flight check returning `true` iff any queued cutscene stem requires `cards/data/`.
    public func requiresCardAssets(forStems stems: [String]) -> Bool {
        !matchingCardStems(forStems: stems).isEmpty
    }

    /// Number of cutscenes covered by this manifest (e.g. `8`).
    public var supportedCutsceneCount: Int {
        supportedStems.count
    }
}

/// Runtime asset pack categories managed under `~/Library/Application Support/Charlotte/` and
/// `~/Library/Caches/Charlotte/`.
public enum AssetPack: String, Sendable, CaseIterable, Codable, Hashable {
    case keys
    case subtitles
    case cards
    case fonts
    case downloadCache
}

/// Disk usage summary across all Charlotte runtime directories.
public struct AssetDiskUsageSummary: Sendable, Equatable {
    public let bytesByPack: [AssetPack: Int64]

    public var totalBytes: Int64 {
        bytesByPack.values.reduce(0, +)
    }

    public init(bytesByPack: [AssetPack: Int64]) {
        self.bytesByPack = bytesByPack
    }
}

/// Current installation and integrity status of on-demand `cards/data/`.
public enum CardAssetsStatus: Sendable, Equatable {
    case notInstalled
    case installed(commit: String, cutsceneCount: Int, fileCount: Int, diskBytes: Int64)
    case needsUpdate(
        installedCommit: String,
        expectedCommit: String,
        cutsceneCount: Int,
        fileCount: Int,
        diskBytes: Int64
    )
    case corrupted(missingFiles: [String], mismatchedFiles: [String])

    /// Number of supported cutscenes when installed or when an update is available.
    public var cutsceneCount: Int? {
        switch self {
        case .installed(_, let cutsceneCount, _, _),
             .needsUpdate(_, _, let cutsceneCount, _, _):
            return cutsceneCount
        case .notInstalled, .corrupted:
            return nil
        }
    }

    /// Number of asset files tracked by the manifest when installed or when an update is available.
    public var fileCount: Int? {
        switch self {
        case .installed(_, _, let fileCount, _),
             .needsUpdate(_, _, _, let fileCount, _):
            return fileCount
        case .notInstalled, .corrupted:
            return nil
        }
    }

    /// Total bytes occupied on disk when installed or when an update is available.
    public var diskUsageBytes: Int64? {
        switch self {
        case .installed(_, _, _, let diskBytes),
             .needsUpdate(_, _, _, _, let diskBytes):
            return diskBytes
        case .notInstalled, .corrupted:
            return nil
        }
    }
}

/// Progress states emitted during an on-demand asset transfer.
public enum AssetTransferState: Sendable, Equatable {
    case idle
    case checking
    case downloading(bytesReceived: Int64, bytesExpected: Int64?)
    case extracting
    case verifying(filesVerified: Int, totalFiles: Int)
    case installed(commit: String, diskBytes: Int64)
    case cancelled
    case failed(String)
}

/// Errors thrown by `AssetManager`.
public enum AssetManagerError: Error, Sendable, Equatable, LocalizedError {
    case bundledManifestMissing
    case invalidArchiveURL(String)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case downloadFailed(String)
    case extractionFailed(String)
    case missingManifestFile(String)
    case checksumMismatch(path: String, expected: String, actual: String)
    case sizeMismatch(path: String, expected: Int, actual: Int)
    case unsafeArchivePath(String)
    case swapFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bundledManifestMissing:
            "Bundled cards-manifest.json could not be located in CharlotteResources."
        case .invalidArchiveURL(let raw):
            "Invalid asset archive URL: \(raw)"
        case .insufficientDiskSpace(let required, let available):
            "Insufficient disk space: \(required) bytes required, \(available) bytes available."
        case .downloadFailed(let detail):
            "Asset download failed: \(detail)"
        case .extractionFailed(let detail):
            "Asset archive extraction failed: \(detail)"
        case .missingManifestFile(let path):
            "Required manifest file missing from downloaded archive: \(path)"
        case .checksumMismatch(let path, let expected, let actual):
            "SHA-256 verification failed for \(path): expected \(expected), got \(actual)."
        case .sizeMismatch(let path, let expected, let actual):
            "Size mismatch for \(path): expected \(expected) bytes, got \(actual) bytes."
        case .unsafeArchivePath(let path):
            "Archive contained an unsafe or forbidden path: \(path)"
        case .swapFailed(let detail):
            "Atomic asset installation failed: \(detail)"
        }
    }
}

/// Injectable resumable/cancellable download transport for large asset archives.
public protocol AssetDownloadTransport: Sendable {
    /// Downloads `url` to a local temporary file, optionally resuming from `resumeDataURL`,
    /// reporting byte progress, and saving resume data on cancellation or failure.
    func downloadArchive(
        from url: URL,
        destinationURL: URL,
        resumeDataURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> URL
}

/// Production `URLSessionDownloadTask`-backed transport supporting resumable downloads and
/// clean task cancellation.
public final class URLSessionAssetDownloadTransport: AssetDownloadTransport, Sendable {
    private let configuration: URLSessionConfiguration
    private let userAgent: String

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        userAgent: String = "charlotte-macos/1.0"
    ) {
        self.configuration = configuration
        self.userAgent = userAgent
    }

    public func downloadArchive(
        from url: URL,
        destinationURL: URL,
        resumeDataURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(
            at: resumeDataURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let existingResumeData = try? Data(contentsOf: resumeDataURL)

        let delegate = DownloadTaskDelegate(
            destinationURL: destinationURL,
            resumeDataURL: resumeDataURL,
            onProgress: onProgress
        )
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task: URLSessionDownloadTask
        if let existingResumeData, !existingResumeData.isEmpty {
            task = session.downloadTask(withResumeData: existingResumeData)
        } else {
            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            task = session.downloadTask(with: request)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.setContinuation(continuation)
                if Task.isCancelled {
                    task.cancel { resumeData in
                        if let resumeData, !resumeData.isEmpty {
                            try? CharlotteFileOps.writeAtomically(resumeData, to: resumeDataURL)
                        }
                    }
                    delegate.finish(with: .failure(CancellationError()))
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel { resumeData in
                if let resumeData, !resumeData.isEmpty {
                    try? CharlotteFileOps.writeAtomically(resumeData, to: resumeDataURL)
                }
            }
            delegate.finish(with: .failure(CancellationError()))
        }
    }

    private final class DownloadTaskDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private enum State {
            case idle
            case waiting(CheckedContinuation<URL, any Error>)
            case finished(Result<URL, any Error>)
        }

        private let destinationURL: URL
        private let resumeDataURL: URL
        private let onProgress: @Sendable (Int64, Int64?) -> Void
        private let lock = OSAllocatedUnfairLock<State>(initialState: .idle)

        init(
            destinationURL: URL,
            resumeDataURL: URL,
            onProgress: @escaping @Sendable (Int64, Int64?) -> Void
        ) {
            self.destinationURL = destinationURL
            self.resumeDataURL = resumeDataURL
            self.onProgress = onProgress
        }

        func setContinuation(_ continuation: CheckedContinuation<URL, any Error>) {
            let immediateResult: Result<URL, any Error>? = lock.withLock { state in
                switch state {
                case .idle:
                    state = .waiting(continuation)
                    return nil
                case .finished(let result):
                    return result
                case .waiting:
                    return nil
                }
            }
            if let immediateResult {
                continuation.resume(with: immediateResult)
            }
        }

        func finish(with result: Result<URL, any Error>) {
            let cont: CheckedContinuation<URL, any Error>? = lock.withLock { state in
                switch state {
                case .idle:
                    state = .finished(result)
                    return nil
                case .waiting(let continuation):
                    state = .finished(result)
                    return continuation
                case .finished:
                    return nil
                }
            }
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
            onProgress(totalBytesWritten, expected)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                finish(with: .failure(AssetManagerError.downloadFailed("HTTP \(http.statusCode)")))
                return
            }
            do {
                try CharlotteFileOps.copyAtomically(from: location, to: destinationURL)
                try? FileManager.default.removeItem(at: resumeDataURL)
                finish(with: .success(destinationURL))
            } catch {
                finish(with: .failure(error))
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: (any Error)?
        ) {
            guard let error else { return }
            let nsError = error as NSError
            if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
               !resumeData.isEmpty
            {
                try? CharlotteFileOps.writeAtomically(resumeData, to: resumeDataURL)
            }
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(AssetManagerError.downloadFailed(error.localizedDescription)))
            }
        }
    }
}

/// Manages on-demand runtime assets (`cards/data/`, `keys.json`, `Subtitle/`, `font/`) under
/// `~/Library/Application Support/Charlotte/` and download staging under `~/Library/Caches/Charlotte/`.
public actor AssetManager {
    private struct InstalledManifestMarker: Codable {
        let schemaVersion: Int
        let upstreamRepo: String
        let upstreamCommit: String
        let fileCount: Int
        let installedAtISO8601: String
    }

    public let paths: CharlottePaths
    public let manifest: CardsManifest

    private let downloadTransport: any AssetDownloadTransport
    private let httpTransport: any HTTPTransport
    private let minimumFreeSpaceMultiplier: Double

    public init(
        paths: CharlottePaths = .resolve(),
        manifest: CardsManifest? = nil,
        downloadTransport: any AssetDownloadTransport = URLSessionAssetDownloadTransport(),
        httpTransport: any HTTPTransport = URLSessionHTTPTransport(),
        minimumFreeSpaceMultiplier: Double = 2.5
    ) throws {
        self.paths = paths
        self.manifest = try manifest ?? CardsManifest.loadBundled()
        self.downloadTransport = downloadTransport
        self.httpTransport = httpTransport
        self.minimumFreeSpaceMultiplier = minimumFreeSpaceMultiplier
    }

    // MARK: - Pre-Flight Checks & Verification

    /// Number of supported cutscenes declared in the bundled `cards-manifest.json` (`0` if unreadable).
    public static var manifestSupportedCutsceneCount: Int {
        (try? CardsManifest.loadBundled().supportedStems.count) ?? 0
    }

    /// Number of supported cutscenes declared in this manager's manifest.
    public nonisolated var manifestSupportedCutsceneCount: Int {
        manifest.supportedStems.count
    }

    /// Returns `true` if any of the given cutscene stems require `cards/data/` assets.
    public nonisolated func requiresCardAssets(forStems stems: [String]) -> Bool {
        manifest.requiresCardAssets(forStems: stems)
    }

    /// Returns deduplicated supported card stems matching the given cutscene stems.
    public nonisolated func matchingCardStems(forStems stems: [String]) -> [String] {
        manifest.matchingCardStems(forStems: stems)
    }

    /// Verifies whether `cards/data/` is installed, up to date, and passes full SHA-256 verification.
    public func verifyInstalledCards() -> CardAssetsStatus {
        let fm = FileManager.default
        let destDir = paths.cardsDataDirectory
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: destDir.path, isDirectory: &isDir), isDir.boolValue else {
            return .notInstalled
        }

        let markerURL = destDir.appendingPathComponent(".installed-manifest.json", isDirectory: false)
        let installedMarker: InstalledManifestMarker?
        if let data = try? Data(contentsOf: markerURL) {
            installedMarker = try? JSONDecoder().decode(InstalledManifestMarker.self, from: data)
        } else {
            installedMarker = nil
        }

        if let marker = installedMarker, marker.upstreamCommit != manifest.upstreamCommit {
            let bytes = CharlotteFileOps.diskUsageBytes(at: destDir)
            return .needsUpdate(
                installedCommit: marker.upstreamCommit,
                expectedCommit: manifest.upstreamCommit,
                cutsceneCount: manifest.supportedStems.count,
                fileCount: manifest.files.count,
                diskBytes: bytes
            )
        }

        var missing: [String] = []
        var mismatched: [String] = []
        for entry in manifest.files {
            let fileURL = destDir.appendingPathComponent(entry.path, isDirectory: false)
            guard fm.fileExists(atPath: fileURL.path) else {
                missing.append(entry.path)
                continue
            }
            guard let actualHash = Self.sha256Hex(ofFileAt: fileURL),
                  actualHash == entry.sha256.lowercased()
            else {
                mismatched.append(entry.path)
                continue
            }
        }

        if !missing.isEmpty || !mismatched.isEmpty {
            return .corrupted(missingFiles: missing, mismatchedFiles: mismatched)
        }

        let commit = installedMarker?.upstreamCommit ?? manifest.upstreamCommit
        let bytes = CharlotteFileOps.diskUsageBytes(at: destDir)
        return .installed(
            commit: commit,
            cutsceneCount: manifest.supportedStems.count,
            fileCount: manifest.files.count,
            diskBytes: bytes
        )
    }

    // MARK: - Download, Extract, Verify, Atomic Swap

    /// Downloads, extracts, SHA-256 verifies, and atomically installs `cards/data/` from the pinned
    /// upstream archive into `paths.cardsDataDirectory`.
    @discardableResult
    public func installCardAssets(
        progress: (@Sendable (AssetTransferState) -> Void)? = nil
    ) async throws -> CardAssetsStatus {
        progress?(.checking)
        try Task.checkCancellation()

        try checkAvailableDiskSpace()

        guard let archiveURL = URL(string: manifest.archiveURL) else {
            throw AssetManagerError.invalidArchiveURL(manifest.archiveURL)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: paths.downloadsCacheDirectory, withIntermediateDirectories: true)

        let ext = archiveURL.path.hasSuffix(".zip") ? "zip" : "tar.gz"
        let downloadedArchiveURL = paths.downloadsCacheDirectory
            .appendingPathComponent("cards-\(manifest.upstreamCommit.prefix(12)).\(ext)", isDirectory: false)
        let resumeDataURL = paths.downloadsCacheDirectory
            .appendingPathComponent("cards-\(manifest.upstreamCommit.prefix(12)).resume", isDirectory: false)

        let archiveFile: URL
        do {
            archiveFile = try await downloadTransport.downloadArchive(
                from: archiveURL,
                destinationURL: downloadedArchiveURL,
                resumeDataURL: resumeDataURL
            ) { received, expected in
                progress?(.downloading(bytesReceived: received, bytesExpected: expected))
            }
        } catch is CancellationError {
            progress?(.cancelled)
            throw CancellationError()
        } catch {
            progress?(.failed(error.localizedDescription))
            throw error
        }

        try Task.checkCancellation()
        let status = try installCardAssetsFromLocalArchive(archiveFile, progress: progress)
        // Remove the temporary downloaded archive & resume state once atomic install succeeds.
        try? fm.removeItem(at: downloadedArchiveURL)
        if archiveFile != downloadedArchiveURL {
            let canonicalCache = CharlotteFileOps.canonicalURL(for: paths.downloadsCacheDirectory).path
            let canonicalArchive = CharlotteFileOps.canonicalURL(for: archiveFile).path
            if canonicalArchive.hasPrefix(canonicalCache + "/") {
                try? fm.removeItem(at: archiveFile)
            }
        }
        try? fm.removeItem(at: resumeDataURL)
        return status
    }

    /// Streams `AssetTransferState` updates while running `installCardAssets`.
    public nonisolated func installCardAssetsStream() -> AsyncStream<AssetTransferState> {
        AsyncStream { continuation in
            let emittedTerminal = OSAllocatedUnfairLock<Bool>(initialState: false)
            let emit: @Sendable (AssetTransferState) -> Void = { state in
                switch state {
                case .installed, .cancelled, .failed:
                    let shouldEmit = emittedTerminal.withLock { already -> Bool in
                        if already { return false }
                        already = true
                        return true
                    }
                    if shouldEmit {
                        continuation.yield(state)
                    }
                default:
                    continuation.yield(state)
                }
            }
            let task = Task {
                do {
                    _ = try await self.installCardAssets(progress: emit)
                    continuation.finish()
                } catch is CancellationError {
                    emit(.cancelled)
                    continuation.finish()
                } catch {
                    emit(.failed(error.localizedDescription))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Extracts, verifies SHA-256 of every manifest entry, and atomically swaps a local `.tar.gz`
    /// or `.zip` archive into `paths.cardsDataDirectory`.
    ///
    /// On ANY extraction error, path traversal/symlink attempt, missing file, or SHA-256 mismatch,
    /// staging is deleted cleanly and any pre-existing `cards/data/` remains completely untouched.
    @discardableResult
    public func installCardAssetsFromLocalArchive(
        _ archiveFileURL: URL,
        progress: (@Sendable (AssetTransferState) -> Void)? = nil
    ) throws -> CardAssetsStatus {
        progress?(.extracting)

        let archiveBytes: Data
        do {
            archiveBytes = try Data(contentsOf: archiveFileURL)
        } catch {
            let err = AssetManagerError.extractionFailed(error.localizedDescription)
            progress?(.failed(err.localizedDescription))
            throw err
        }

        let isZip = archiveBytes.count >= 4
            && archiveBytes[archiveBytes.startIndex] == 0x50
            && archiveBytes[archiveBytes.index(after: archiveBytes.startIndex)] == 0x4B

        let extractedEntries: [ArchiveEntry]
        do {
            if isZip {
                extractedEntries = try ArchiveExtractor.extractZipEntries(
                    from: archiveBytes,
                    skipUnsafePaths: false
                )
            } else {
                extractedEntries = try ArchiveExtractor.extractTarGzEntries(
                    from: archiveBytes,
                    pathFilter: nil
                )
            }
        } catch let error as ArchiveExtractionError {
            let mapped: AssetManagerError
            switch error {
            case .unsafePath(let p), .forbiddenLinkEntry(let p):
                mapped = .unsafeArchivePath(p)
            default:
                mapped = .extractionFailed(error.localizedDescription)
            }
            progress?(.failed(mapped.localizedDescription))
            throw mapped
        } catch {
            let mapped = AssetManagerError.extractionFailed(error.localizedDescription)
            progress?(.failed(mapped.localizedDescription))
            throw mapped
        }

        // Collect entries located under `*/cards/data/<rel>` or `cards/data/<rel>`.
        var byRelativePath: [String: Data] = [:]
        for entry in extractedEntries {
            guard let rel = Self.extractCardsDataRelativePath(from: entry.path) else {
                continue
            }
            guard ArchiveExtractor.validateArchivePath(rel) else {
                let err = AssetManagerError.unsafeArchivePath(entry.path)
                progress?(.failed(err.localizedDescription))
                throw err
            }
            byRelativePath[rel] = entry.data
        }

        return try stageVerifyAndAtomicallySwap(entriesByRelativePath: byRelativePath, progress: progress)
    }

    /// Performs a per-file raw delta install/repair, downloading ONLY missing or SHA-256-mismatched
    /// files from `manifest.rawBaseURL` and atomically swapping the verified staging directory.
    @discardableResult
    public func repairOrUpdateCardAssetsPerFile(
        progress: (@Sendable (AssetTransferState) -> Void)? = nil
    ) async throws -> CardAssetsStatus {
        progress?(.checking)
        try Task.checkCancellation()
        try checkAvailableDiskSpace()

        var entriesByRel: [String: Data] = [:]
        let fm = FileManager.default
        let existingRoot = paths.cardsDataDirectory
        let total = manifest.files.count
        var completed = 0

        for entry in manifest.files {
            try Task.checkCancellation()
            let existingURL = existingRoot.appendingPathComponent(entry.path, isDirectory: false)
            if fm.fileExists(atPath: existingURL.path),
               let existingData = try? Data(contentsOf: existingURL),
               existingData.count == entry.size,
               Self.sha256Hex(of: existingData) == entry.sha256.lowercased()
            {
                entriesByRel[entry.path] = existingData
            } else {
                guard let url = URL(string: "\(manifest.rawBaseURL)/\(entry.path)") else {
                    throw AssetManagerError.invalidArchiveURL("\(manifest.rawBaseURL)/\(entry.path)")
                }
                let response = try await httpTransport.get(url: url, headers: [:], timeout: 30.0)
                guard response.statusCode == 200 else {
                    throw AssetManagerError.downloadFailed("HTTP \(response.statusCode) for \(entry.path)")
                }
                entriesByRel[entry.path] = response.data
            }
            completed += 1
            progress?(.verifying(filesVerified: completed, totalFiles: total))
        }

        return try stageVerifyAndAtomicallySwap(entriesByRelativePath: entriesByRel, progress: progress)
    }

    // MARK: - Disk Usage & Cleanup APIs

    public func diskUsage(for pack: AssetPack) -> Int64 {
        CharlotteFileOps.diskUsageBytes(at: url(for: pack))
    }

    public func diskUsageSummary() -> AssetDiskUsageSummary {
        var map: [AssetPack: Int64] = [:]
        for pack in AssetPack.allCases {
            map[pack] = diskUsage(for: pack)
        }
        return AssetDiskUsageSummary(bytesByPack: map)
    }

    public func clearDownloadCache() throws {
        let fm = FileManager.default
        let dir = paths.downloadsCacheDirectory
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    public func removeAssetPack(_ pack: AssetPack) throws {
        let fm = FileManager.default
        let target = url(for: pack)
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
    }

    public nonisolated func url(for pack: AssetPack) -> URL {
        switch pack {
        case .keys: paths.keysFileURL
        case .subtitles: paths.subtitlesDirectory
        case .cards: paths.cardsDataDirectory
        case .fonts: paths.fontsDirectory
        case .downloadCache: paths.downloadsCacheDirectory
        }
    }

    // MARK: - Private Staging, Hashing & Atomic Swap

    private func stageVerifyAndAtomicallySwap(
        entriesByRelativePath: [String: Data],
        progress: (@Sendable (AssetTransferState) -> Void)?
    ) throws -> CardAssetsStatus {
        let fm = FileManager.default
        let cardsParent = paths.cardsDataDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: cardsParent, withIntermediateDirectories: true)

        // Stage on the SAME volume/directory as destination for O(1) atomic APFS replaceItemAt.
        let stagingDir = cardsParent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let canonicalStaging = CharlotteFileOps.canonicalURL(for: stagingDir)

        do {
            let total = manifest.files.count
            for (index, entry) in manifest.files.enumerated() {
                guard ArchiveExtractor.validateArchivePath(entry.path) else {
                    throw AssetManagerError.unsafeArchivePath(entry.path)
                }
                guard let fileData = entriesByRelativePath[entry.path] else {
                    throw AssetManagerError.missingManifestFile(entry.path)
                }
                guard fileData.count == entry.size else {
                    throw AssetManagerError.sizeMismatch(
                        path: entry.path,
                        expected: entry.size,
                        actual: fileData.count
                    )
                }
                let actualHash = Self.sha256Hex(of: fileData)
                guard actualHash == entry.sha256.lowercased() else {
                    throw AssetManagerError.checksumMismatch(
                        path: entry.path,
                        expected: entry.sha256.lowercased(),
                        actual: actualHash
                    )
                }

                let targetURL = stagingDir.appendingPathComponent(entry.path, isDirectory: false)
                let parentURL = targetURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)

                // Final belt-and-suspenders canonical prefix check inside staging.
                let canonicalParent = CharlotteFileOps.canonicalURL(for: parentURL)
                guard canonicalParent.path == canonicalStaging.path
                    || canonicalParent.path.hasPrefix(canonicalStaging.path + "/")
                else {
                    throw AssetManagerError.unsafeArchivePath(entry.path)
                }

                try fileData.write(to: targetURL, options: [])
                progress?(.verifying(filesVerified: index + 1, totalFiles: total))
            }

            // Write installed marker inside staging BEFORE atomic swap.
            let marker = InstalledManifestMarker(
                schemaVersion: manifest.schemaVersion,
                upstreamRepo: manifest.upstreamRepo,
                upstreamCommit: manifest.upstreamCommit,
                fileCount: manifest.files.count,
                installedAtISO8601: ISO8601DateFormatter().string(from: Date())
            )
            let markerData = try JSONEncoder().encode(marker)
            try markerData.write(
                to: stagingDir.appendingPathComponent(".installed-manifest.json", isDirectory: false),
                options: []
            )

            // Atomic swap into paths.cardsDataDirectory.
            let destination = paths.cardsDataDirectory
            do {
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(
                        destination,
                        withItemAt: stagingDir,
                        backupItemName: nil,
                        options: []
                    )
                } else {
                    try fm.moveItem(at: stagingDir, to: destination)
                }
            } catch {
                throw AssetManagerError.swapFailed(error.localizedDescription)
            }

            let diskBytes = CharlotteFileOps.diskUsageBytes(at: destination)
            let status = CardAssetsStatus.installed(
                commit: manifest.upstreamCommit,
                cutsceneCount: manifest.supportedStems.count,
                fileCount: manifest.files.count,
                diskBytes: diskBytes
            )
            progress?(.installed(commit: manifest.upstreamCommit, diskBytes: diskBytes))
            return status
        } catch {
            try? fm.removeItem(at: stagingDir)
            progress?(.failed(error.localizedDescription))
            throw error
        }
    }

    private func checkAvailableDiskSpace() throws {
        guard minimumFreeSpaceMultiplier > 0, manifest.totalBytes > 0 else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: paths.dataDirectory, withIntermediateDirectories: true)
        let requiredBytes = Int64(Double(manifest.totalBytes) * minimumFreeSpaceMultiplier)
        let values = try? paths.dataDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        )
        let available: Int64?
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            available = important
        } else if let basic = values?.volumeAvailableCapacity {
            available = Int64(basic)
        } else {
            available = nil
        }
        if let available, available < requiredBytes {
            throw AssetManagerError.insufficientDiskSpace(
                requiredBytes: requiredBytes,
                availableBytes: available
            )
        }
    }

    private static func extractCardsDataRelativePath(from archivePath: String) -> String? {
        if archivePath.hasPrefix("cards/data/") {
            return String(archivePath.dropFirst("cards/data/".count))
        }
        if let range = archivePath.range(of: "/cards/data/") {
            let rel = String(archivePath[range.upperBound...])
            return rel.isEmpty ? nil : rel
        }
        return nil
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return nil
        }
        return sha256Hex(of: data)
    }
}
