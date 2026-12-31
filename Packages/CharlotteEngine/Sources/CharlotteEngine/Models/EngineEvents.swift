// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Lifecycle state for a queued cutscene job, matching upstream `MonsieurVerite` `v3.0.2`.
public enum JobStatus: String, Sendable, Codable, Equatable, Hashable {
    case pending
    case queued
    case running
    case done
    /// Requested re-encode or name-card bake failed and fell back to a valid lossless/card-only `.mkv`.
    case notEncoded
    case skipped
    case error
    case cancelled
}

/// Wire status carried by `.result` events (`"ok"` vs `"encode_failed"`).
public enum ResultStatus: String, Sendable, Codable, Equatable, Hashable {
    case ok = "ok"
    case encodeFailed = "encode_failed"

    public var jobStatus: JobStatus {
        switch self {
        case .ok: .done
        case .encodeFailed: .notEncoded
        }
    }
}

/// Reason a cutscene job was skipped without error.
public enum SkipReason: String, Sendable, Codable, Equatable, Hashable {
    case exists = "exists"
    case noKey = "no_key"
    case requested = "requested"
}

/// Structured pipeline stage identifiers emitted in stage/progress events.
public enum EngineStage: String, Sendable, Codable, Equatable, Hashable {
    case demux
    case crack
    case ffmpeg
    case subtitles
    case download
}

/// Log severity levels emitted in `.log` events.
public enum LogLevel: String, Sendable, Codable, Equatable, Hashable {
    case debug
    case info
    case warning
    case error
}

/// Probe metadata for a single `.usm` cutscene.
public struct ProbeResult: Sendable, Codable, Equatable {
    public let file: String
    public let stem: String
    public let hasKey: Bool
    public let version: String?
    public let subtitles: [String]
    public let streamCipher: Bool

    public init(
        file: String,
        stem: String,
        hasKey: Bool,
        version: String?,
        subtitles: [String],
        streamCipher: Bool
    ) {
        self.file = file
        self.stem = stem
        self.hasKey = hasKey
        self.version = version
        self.subtitles = subtitles
        self.streamCipher = streamCipher
    }
}

/// Offline pre-7.1 key recovery outcome for a single `.usm` file.
public struct CrackFileResult: Sendable, Codable, Equatable {
    public let file: String
    public let stem: String
    public let combinedKey: UInt64?
    public let videoKey: UInt64?
    public let reason: String?

    public init(
        file: String,
        stem: String,
        combinedKey: UInt64?,
        videoKey: UInt64?,
        reason: String?
    ) {
        self.file = file
        self.stem = stem
        self.combinedKey = combinedKey
        self.videoKey = videoKey
        self.reason = reason
    }
}

/// Aggregate summary returned by `CutsceneEngine.crackAll`.
public struct CrackSummary: Sendable, Codable, Equatable {
    public let recovered: Int
    public let unrecovered: Int
    public let failures: [String: String]

    public init(recovered: Int, unrecovered: Int, failures: [String: String] = [:]) {
        self.recovered = recovered
        self.unrecovered = unrecovered
        self.failures = failures
    }
}

/// Aggregate summary returned by `CutsceneEngine.processAll`.
public struct BatchSummary: Sendable, Codable, Equatable {
    public let totalFiles: Int
    public let succeededFiles: [String]
    /// Files where encoding failed and a fallback `.mkv` was saved (`status == "encode_failed"`).
    public let notEncodedFiles: [String]
    public let skippedFiles: [String]
    public let failedFiles: [String: String]
    public let cancelledAtFile: String?

    public var failureCount: Int {
        failedFiles.count
    }

    public init(
        totalFiles: Int,
        succeededFiles: [String] = [],
        notEncodedFiles: [String] = [],
        skippedFiles: [String] = [],
        failedFiles: [String: String] = [:],
        cancelledAtFile: String? = nil
    ) {
        self.totalFiles = totalFiles
        self.succeededFiles = succeededFiles
        self.notEncodedFiles = notEncodedFiles
        self.skippedFiles = skippedFiles
        self.failedFiles = failedFiles
        self.cancelledAtFile = cancelledAtFile
    }
}

/// Structured event stream emitted by ``CutsceneEngine`` for both the AppKit desktop UI and `charlotte-cli --json`.
public enum EngineEvent: Sendable, Equatable {
    case sessionStart(version: String)
    case log(level: LogLevel, message: String)
    case stageStart(stage: String, total: Int64?, unit: String?)
    case stageEnd(stage: String)
    case progress(stage: String, current: Int64, total: Int64)
    case jobStart(file: String, stem: String)
    case jobSkipped(file: String, reason: SkipReason)
    case result(file: String, stem: String, outputPath: String, status: ResultStatus)
    case error(file: String, message: String)
    case cancelled(file: String)
    case probe(ProbeResult)
    case crack(CrackFileResult)
    case crackSummary(CrackSummary)

    /// Encodes this event as a single-line NDJSON string matching upstream `utils/reporter/json.py`
    /// and `MonsieurVerite/Engine/EngineEvent.cs`.
    public func ndjsonLine() throws -> String {
        let payload: [String: JSONValue]
        switch self {
        case .sessionStart(let version):
            payload = [
                "type": .string("session_start"),
                "version": .string(version),
            ]
        case .log(let level, let message):
            payload = [
                "type": .string("log"),
                "level": .string(level.rawValue),
                "message": .string(message),
            ]
        case .stageStart(let stage, let total, let unit):
            var obj: [String: JSONValue] = [
                "type": .string("stage"),
                "stage": .string(stage),
                "status": .string("start"),
            ]
            if let total {
                obj["total"] = .int64(total)
            }
            if let unit {
                obj["unit"] = .string(unit)
            }
            payload = obj
        case .stageEnd(let stage):
            payload = [
                "type": .string("stage"),
                "stage": .string(stage),
                "status": .string("end"),
            ]
        case .progress(let stage, let current, let total):
            payload = [
                "type": .string("progress"),
                "stage": .string(stage),
                "current": .int64(current),
                "total": .int64(total),
            ]
        case .jobStart(let file, let stem):
            payload = [
                "type": .string("job_start"),
                "file": .string(file),
                "stem": .string(stem),
            ]
        case .jobSkipped(let file, let reason):
            payload = [
                "type": .string("job_skipped"),
                "file": .string(file),
                "reason": .string(reason.rawValue),
            ]
        case .result(let file, let stem, let outputPath, let status):
            payload = [
                "type": .string("result"),
                "file": .string(file),
                "stem": .string(stem),
                "output": .string(outputPath),
                "status": .string(status.rawValue),
            ]
        case .error(let file, let message):
            payload = [
                "type": .string("error"),
                "file": .string(file),
                "message": .string(message),
            ]
        case .cancelled(let file):
            payload = [
                "type": .string("cancelled"),
                "file": .string(file),
            ]
        case .probe(let probe):
            payload = [
                "type": .string("probe"),
                "file": .string(probe.file),
                "stem": .string(probe.stem),
                "key": .bool(probe.hasKey),
                "version": probe.version.map(JSONValue.string) ?? .null,
                "subtitles": .array(probe.subtitles.map(JSONValue.string)),
                "stream_cipher": .bool(probe.streamCipher),
            ]
        case .crack(let crack):
            payload = [
                "type": .string("crack"),
                "file": .string(crack.file),
                "stem": .string(crack.stem),
                "key": crack.combinedKey.map(JSONValue.uint64) ?? .null,
                "video_key": crack.videoKey.map(JSONValue.uint64) ?? .null,
                "reason": crack.reason.map(JSONValue.string) ?? .null,
            ]
        case .crackSummary(let summary):
            payload = [
                "type": .string("crack_summary"),
                "recovered": .int64(Int64(summary.recovered)),
                "unrecovered": .int64(Int64(summary.unrecovered)),
            ]
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(JSONValue.object(payload))
        return String(decoding: data, as: UTF8.self)
    }
}
