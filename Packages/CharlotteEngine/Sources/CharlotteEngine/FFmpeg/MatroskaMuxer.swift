// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import Foundation

/// Matroska (`.mkv`) muxer matching upstream `stages/mux.py` and `v3.0.2` atomic `.mkv.part` preservation.
public struct MatroskaMuxer: Sendable {
    public typealias ReplaceHandler = @Sendable (_ partialURL: URL, _ finalURL: URL) throws -> Void

    public let ffmpegRunner: FFmpegRunner
    private let replaceHandler: ReplaceHandler

    public init(
        ffmpegRunner: FFmpegRunner,
        replaceHandler: @escaping ReplaceHandler = MatroskaMuxer.defaultAtomicReplace
    ) {
        self.ffmpegRunner = ffmpegRunner
        self.replaceHandler = replaceHandler
    }

    /// Extracts the trailing `_`-delimited track code (channel index or subtitle language) from a file URL.
    public static func trackCode(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let lastUnderscore = stem.lastIndex(of: "_") else {
            return stem
        }
        return String(stem[stem.index(after: lastUnderscore)...])
    }

    /// Builds Matroska muxing arguments appended after the leading video `-i <input>` option.
    ///
    /// Preserves exact upstream `stages/mux.py:mux_args()` ordering and metadata conventions:
    /// - Single audio track is tagged `zxx` (music-only cutscenes such as `Video_Reunion`).
    /// - Multiple audio tracks map channel `0/1/2/3` -> `zh/en/ja/ko` (else `und`), sorted with `defaultAudio` first.
    /// - Subtitle tracks use BCP-47 tags (`zh-Hans`, `zh-Hant`, `ja`, `ko`, ...), sorted with `defaultSubtitle` first.
    /// - Font attachments (`application/x-truetype-font`) are attached ONLY when soft subtitles are present.
    /// - `-timestamp_scale 1000000` is emitted ONLY when `supportsTimestampScale == true`.
    public static func buildMuxArguments(
        outputURL: URL,
        codecArgs: [String],
        audioURLs: [URL],
        subtitleURLs: [URL],
        fontURLs: [URL],
        defaultAudio: AudioLanguage,
        defaultSubtitle: SubtitleLanguage,
        supportsTimestampScale: Bool
    ) -> [String] {
        let taggedAudio: [(url: URL, lang: String)]
        if audioURLs.count == 1 {
            taggedAudio = [(audioURLs[0], "zxx")]
        } else {
            taggedAudio = audioURLs.map { url in
                let code = trackCode(for: url)
                let lang: String
                if let channel = Int(code), let audioLang = AudioLanguage(channelIndex: channel) {
                    lang = audioLang.rawValue
                } else {
                    lang = "und"
                }
                return (url, lang)
            }
        }

        let sortedAudio = taggedAudio.sorted { lhs, rhs in
            let lhsNotDefault = lhs.lang != defaultAudio.rawValue
            let rhsNotDefault = rhs.lang != defaultAudio.rawValue
            if lhsNotDefault != rhsNotDefault {
                return !lhsNotDefault
            }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        let taggedSubtitles: [(url: URL, code: String)] = subtitleURLs.map { url in
            (url, trackCode(for: url))
        }
        let sortedSubtitles = taggedSubtitles.sorted { lhs, rhs in
            let lhsNotDefault = lhs.code.uppercased() != defaultSubtitle.rawValue
            let rhsNotDefault = rhs.code.uppercased() != defaultSubtitle.rawValue
            if lhsNotDefault != rhsNotDefault {
                return !lhsNotDefault
            }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        var args: [String] = []
        for (url, _) in sortedAudio {
            args += ["-i", url.path]
        }
        for (url, _) in sortedSubtitles {
            args += ["-i", url.path]
        }

        let totalInputs = 1 + sortedAudio.count + sortedSubtitles.count
        for index in 0..<totalInputs {
            args += ["-map", String(index)]
        }

        args.append(contentsOf: codecArgs)

        for (index, (_, lang)) in sortedAudio.enumerated() {
            args += ["-metadata:s:a:\(index)", "language=\(lang)"]
            args += ["-disposition:a:\(index)", index == 0 ? "default" : "0"]
        }

        for (index, (_, code)) in sortedSubtitles.enumerated() {
            let bcp47 = SubtitleLanguage(rawValue: code.uppercased())?.bcp47Tag ?? code.lowercased()
            args += ["-metadata:s:s:\(index)", "language=\(bcp47)"]
            args += ["-disposition:s:\(index)", code.uppercased() == defaultSubtitle.rawValue ? "default" : "0"]
        }

        if !sortedSubtitles.isEmpty {
            for (index, fontURL) in fontURLs.enumerated() {
                args += [
                    "-attach", fontURL.path,
                    "-metadata:s:t:\(index)", "mimetype=application/x-truetype-font",
                    "-metadata:s:t:\(index)", "filename=\(fontURL.lastPathComponent)",
                ]
            }
        }

        if supportsTimestampScale {
            args += ["-timestamp_scale", "1000000"]
        }

        args += ["-f", "matroska", outputURL.path]
        return args
    }

    /// Performs a lossless stream-copy Matroska mux into `partialOutputURL`.
    public func muxLossless(
        videoURL: URL,
        partialOutputURL: URL,
        audioURLs: [URL],
        subtitleURLs: [URL],
        fontURLs: [URL],
        defaultAudio: AudioLanguage,
        defaultSubtitle: SubtitleLanguage,
        ffmpegURL: URL? = nil
    ) async throws {
        let resolvedFFmpeg = try ffmpegURL ?? ffmpegRunner.resolveFFmpegURL()
        let supportsTimestampScale = try await ffmpegRunner.supportsMatroskaTimestampScale(ffmpegURL: resolvedFFmpeg)
        let outputArgs = Self.buildMuxArguments(
            outputURL: partialOutputURL,
            codecArgs: ["-c", "copy"],
            audioURLs: audioURLs,
            subtitleURLs: subtitleURLs,
            fontURLs: fontURLs,
            defaultAudio: defaultAudio,
            defaultSubtitle: defaultSubtitle,
            supportsTimestampScale: supportsTimestampScale
        )
        try await ffmpegRunner.runFFmpeg(
            arguments: ["-i", videoURL.path] + outputArgs,
            errorContext: "Muxing failed",
            ffmpegURL: resolvedFFmpeg
        )
    }

    /// Atomically moves a completed `<stem>.mkv.part` file to `<stem>.mkv`.
    ///
    /// Callers MUST detach `partialURL` from their intermediate cleanup list BEFORE invoking this method
    /// so that any failure during replacement preserves the finished `.mkv.part` on disk (`v3.0.2` `cd7e43e`).
    public func finalizeOutput(partialURL: URL, finalURL: URL) throws {
        do {
            try replaceHandler(partialURL, finalURL)
        } catch {
            throw EngineError.outputSaveFailed(
                fileName: finalURL.lastPathComponent,
                underlyingMessage: error.localizedDescription,
                preservedPartialPath: partialURL.path
            )
        }
    }

    /// Ensures the output directory exists upfront, converting filesystem failures into structured
    /// `EngineError.outputFolderCreationFailed` (`v3.0.2` `780ea7f`).
    public static func ensureOutputDirectory(_ directoryURL: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            throw EngineError.outputFolderCreationFailed(
                path: directoryURL.path,
                underlyingMessage: error.localizedDescription
            )
        }
    }

    /// Default atomic replacement preserving `partialURL` intact whenever the destination cannot be replaced.
    public static func defaultAtomicReplace(partialURL: URL, finalURL: URL) throws {
        let fm = FileManager.default
        let parent = finalURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: finalURL.path, isDirectory: &isDir) {
            if isDir.boolValue {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(EISDIR),
                    userInfo: [NSLocalizedDescriptionKey: "Destination path is a directory: \(finalURL.path)"]
                )
            }
            _ = try fm.replaceItemAt(finalURL, withItemAt: partialURL)
        } else {
            try fm.moveItem(at: partialURL, to: finalURL)
        }
    }
}
