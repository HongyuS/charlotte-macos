// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Resolves the `ffmpeg` binary following Charlotte's canonical macOS priority order:
///
/// 1. `CHARLOTTE_FFMPEG` environment variable
/// 2. `<AppBundle>/Contents/Frameworks/CharlotteEngine/bin/ffmpeg`
/// 3. `<executableDirectory>/ffmpeg`
/// 4. `<repoRoot>/.build/tools/ffmpeg` (discovered by walking up from executable or working directory)
/// 5. `PATH` search
public struct FFmpegLocator: Sendable {
    public let environment: [String: String]
    public let appBundleURL: URL?
    public let executableURL: URL?
    public let workingDirectoryURL: URL

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        appBundleURL: URL? = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        workingDirectoryURL: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    ) {
        self.environment = environment
        self.appBundleURL = appBundleURL
        self.executableURL = executableURL
        self.workingDirectoryURL = workingDirectoryURL
    }

    /// Resolves the first existing executable `ffmpeg` binary, or returns `nil` if none found.
    public func locate() -> URL? {
        // 1. Explicit CHARLOTTE_FFMPEG override.
        if let raw = environment["CHARLOTTE_FFMPEG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: false)
            if Self.isExecutableFile(at: url) {
                return url.standardizedFileURL
            }
        }

        // 2. Embedded inside Charlotte.app bundle.
        if let appBundleURL {
            let bundled = appBundleURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Frameworks", isDirectory: true)
                .appendingPathComponent("CharlotteEngine", isDirectory: true)
                .appendingPathComponent("bin", isDirectory: true)
                .appendingPathComponent("ffmpeg", isDirectory: false)
            if Self.isExecutableFile(at: bundled) {
                return bundled.standardizedFileURL
            }
        }

        // 3. Sibling to the running executable (e.g., standalone charlotte-cli distribution).
        if let executableURL {
            let sibling = executableURL
                .deletingLastPathComponent()
                .appendingPathComponent("ffmpeg", isDirectory: false)
            if Self.isExecutableFile(at: sibling) {
                return sibling.standardizedFileURL
            }
        }

        // 4. Repository prebuilt `.build/tools/ffmpeg` (walking upward from executable and cwd).
        var searchOrigins: [URL] = [workingDirectoryURL]
        if let executableURL {
            searchOrigins.insert(executableURL.deletingLastPathComponent(), at: 0)
        }
        for origin in searchOrigins {
            if let found = Self.findToolsFFmpeg(startingAt: origin) {
                return found
            }
        }

        // 5. System PATH lookup.
        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            for rawDir in pathEnv.split(separator: ":") {
                let dir = String(rawDir)
                guard !dir.isEmpty else { continue }
                let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent("ffmpeg", isDirectory: false)
                if Self.isExecutableFile(at: candidate) {
                    return candidate.standardizedFileURL
                }
            }
        }

        return nil
    }

    /// Resolves `ffmpeg` or throws ``EngineError/ffmpegNotFound``.
    public func requireFFmpeg() throws -> URL {
        guard let url = locate() else {
            throw EngineError.ffmpegNotFound
        }
        return url
    }

    private static func findToolsFFmpeg(startingAt startDirectory: URL) -> URL? {
        var current = startDirectory.standardizedFileURL
        for _ in 0..<8 {
            let candidate = current
                .appendingPathComponent(".build", isDirectory: true)
                .appendingPathComponent("tools", isDirectory: true)
                .appendingPathComponent("ffmpeg", isDirectory: false)
            if isExecutableFile(at: candidate) {
                return candidate.standardizedFileURL
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    internal static func isExecutableFile(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return fm.isExecutableFile(atPath: url.path)
    }
}
