import Foundation

/// Canonical runtime directory layout for Charlotte on macOS.
///
/// Supports environment variable overrides (`CHARLOTTE_DATA_DIR`, `CHARLOTTE_CACHE_DIR`,
/// `CHARLOTTE_CARDS_DIR`) for testing and custom installations.
public struct CharlottePaths: Sendable, Equatable, Hashable {
    public let dataDirectory: URL
    public let cacheDirectory: URL
    public let cardsDataDirectory: URL

    public var keysFileURL: URL {
        dataDirectory.appendingPathComponent("keys.json", isDirectory: false)
    }

    public var recoveredKeysFileURL: URL {
        dataDirectory.appendingPathComponent("recovered_keys.json", isDirectory: false)
    }

    public var settingsFileURL: URL {
        dataDirectory.appendingPathComponent("settings.json", isDirectory: false)
    }

    public var subtitlesDirectory: URL {
        dataDirectory.appendingPathComponent("Subtitle", isDirectory: true)
    }

    public var fontsDirectory: URL {
        dataDirectory.appendingPathComponent("font", isDirectory: true)
    }

    public var downloadsCacheDirectory: URL {
        cacheDirectory.appendingPathComponent("downloads", isDirectory: true)
    }

    public init(
        dataDirectory: URL,
        cacheDirectory: URL,
        cardsDataDirectory: URL? = nil
    ) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.cacheDirectory = cacheDirectory.standardizedFileURL
        self.cardsDataDirectory = (cardsDataDirectory
            ?? dataDirectory
                .appendingPathComponent("cards", isDirectory: true)
                .appendingPathComponent("data", isDirectory: true))
            .standardizedFileURL
    }

    /// Resolves standard macOS directories (`~/Library/Application Support/Charlotte` and
    /// `~/Library/Caches/Charlotte`), applying environment overrides when present.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CharlottePaths {
        let dataDir: URL
        if let raw = environment["CHARLOTTE_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            dataDir = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dataDir = homeDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("Charlotte", isDirectory: true)
        }

        let cacheDir: URL
        if let raw = environment["CHARLOTTE_CACHE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            cacheDir = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            cacheDir = homeDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
                .appendingPathComponent("Charlotte", isDirectory: true)
        }

        let cardsDir: URL?
        if let raw = environment["CHARLOTTE_CARDS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            cardsDir = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            cardsDir = nil
        }

        return CharlottePaths(
            dataDirectory: dataDir,
            cacheDirectory: cacheDir,
            cardsDataDirectory: cardsDir
        )
    }
}

/// Safe atomic filesystem helpers shared across CharlotteResources components.
public enum CharlotteFileOps {
    /// Atomically writes `data` to `destinationURL`, creating intermediate parent directories first.
    ///
    /// Writes to a unique temporary file in the destination's parent directory (same filesystem
    /// volume) and replaces/moves it into place so partial writes never corrupt existing files.
    public static func writeAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let tempURL = parent.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        do {
            try data.write(to: tempURL, options: [])
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Atomically copies a file from `sourceURL` to `destinationURL`, creating parent directories first.
    public static func copyAtomically(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let tempURL = parent.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        do {
            try fm.copyItem(at: sourceURL, to: tempURL)
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Returns a canonicalized realpath URL suitable for deduplication.
    public static func canonicalURL(for url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Recursively calculates disk usage in bytes for a file or directory.
    public static func diskUsageBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return 0
        }
        if !isDir.boolValue {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return Int64(values?.fileSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true
            else {
                continue
            }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

/// Lightweight HTTP response returned by `HTTPTransport`.
public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let data: Data
    public let headers: [String: String]

    public init(statusCode: Int, data: Data, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.data = data
        self.headers = headers
    }
}

/// Injectable async HTTP transport used by key, subtitle, and asset managers.
public protocol HTTPTransport: Sendable {
    func get(url: URL, headers: [String: String], timeout: TimeInterval) async throws -> HTTPResponse
}

public extension HTTPTransport {
    func get(url: URL, timeout: TimeInterval = 15.0) async throws -> HTTPResponse {
        try await get(url: url, headers: [:], timeout: timeout)
    }
}

/// Default `URLSession`-backed implementation of `HTTPTransport`.
public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let userAgent: String

    public init(
        session: URLSession = .shared,
        userAgent: String = "charlotte-macos/1.0"
    ) {
        self.session = session
        self.userAgent = userAgent
    }

    public func get(
        url: URL,
        headers: [String: String] = [:],
        timeout: TimeInterval = 15.0
    ) async throws -> HTTPResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headerMap: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                headerMap[k] = v
            }
        }
        return HTTPResponse(statusCode: http.statusCode, data: data, headers: headerMap)
    }
}
