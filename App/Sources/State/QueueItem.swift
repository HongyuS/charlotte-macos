// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteResources
import Foundation

/// Decryption key readiness displayed in the Queue table and right-side Inspector.
public enum QueueKeyState: Int, Sendable, Equatable, Hashable, Comparable {
    case unknown = 0
    case present = 1
    case missing = 2
    case recovered = 3

    public static func < (lhs: QueueKeyState, rhs: QueueKeyState) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Quick scope filter pills displayed in the Queue filter banner.
public enum QueueFilterScope: String, CaseIterable, Sendable, Equatable, Hashable {
    case all
    case missingKey
    case notEncoded
    case errors
}

/// Sortable columns of the main cutscene queue `NSTableView`.
public enum QueueSortKey: String, Sendable, Equatable, Hashable {
    case name
    case size
    case version
    case key
    case subtitles
    case status
    case progress
}

/// Single `.usm` cutscene row in the desktop queue.
///
/// Selection (`NSTableView.selectedRowIndexes`, Inspector focus) is STRICTLY decoupled from
/// batch inclusion (`isChecked`, Column 0 checkbox + `Space` + header checkbox) so inspecting
/// any row never alters the user's checked batch scope.
public struct QueueItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public let fileName: String
    public let stem: String
    public let sizeBytes: Int64

    /// Explicit batch inclusion checkmark (decoupled from `NSTableView` row selection).
    public var isChecked: Bool

    /// Whether `--probe` has inspected this file at least once.
    public var isProbed: Bool
    public var version: String?
    public var streamCipher: Bool
    public var keyState: QueueKeyState
    /// Copyable key value (`videoKey` decimal for pre-7.1, or `audioKey:aesKey` for 7.1+).
    public var videoKey: String?
    /// Cached subtitle language codes (`nil` before probe, `[]` if none found).
    public var subtitles: [String]?
    /// Whether this cutscene stem matches one of the 8 animated name-card stems in `cards-manifest.json`.
    public var hasNameCard: Bool

    public var status: JobStatus
    /// Active pipeline stage (`"demux"`, `"crack"`, `"ffmpeg"`, `"subtitles"`, `"download"`).
    public var stage: String?
    /// Human-readable status detail (skip reason, fallback warning, or error message).
    public var detail: String?
    /// Normalized `[0.0, 1.0]` progress fraction.
    public var progress: Double
    /// Whether the Progress column bar should be visible (`running`, `done`, `notEncoded`, `error`).
    public var hasProgress: Bool
    /// Valid destination `.mkv` path (populated for both `.done` and `.notEncoded` fallback results).
    public var outputPath: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        sizeBytes: Int64,
        hasNameCard: Bool = false,
        isChecked: Bool = false
    ) {
        self.id = id
        self.url = url.standardizedFileURL
        self.fileName = url.lastPathComponent
        self.stem = url.deletingPathExtension().lastPathComponent
        self.sizeBytes = max(0, sizeBytes)
        self.isChecked = isChecked
        self.isProbed = false
        self.version = nil
        self.streamCipher = false
        self.keyState = .unknown
        self.videoKey = nil
        self.subtitles = nil
        self.hasNameCard = hasNameCard
        self.status = .pending
        self.stage = nil
        self.detail = nil
        self.progress = 0.0
        self.hasProgress = false
        self.outputPath = nil
    }

    /// Sort key matching `MonsieurVerite` (`nil < 0 < count`).
    public var subtitleSortKey: Int {
        subtitles?.count ?? -1
    }

    /// Deterministic sort order across all 8 `v3.0.2` statuses.
    public var statusSortOrder: Int {
        switch status {
        case .pending: 0
        case .queued: 1
        case .running: 2
        case .done: 3
        case .notEncoded: 4
        case .skipped: 5
        case .error: 6
        case .cancelled: 7
        }
    }

    /// Computes the predicted destination `.mkv` path under the current output directory and `RunOptions`.
    public func predictedOutputURL(outputDirectory: URL, flatOutput: Bool) -> URL {
        if flatOutput {
            return outputDirectory.appendingPathComponent("\(stem).mkv", isDirectory: false)
        }
        return outputDirectory
            .appendingPathComponent(stem, isDirectory: true)
            .appendingPathComponent("\(stem).mkv", isDirectory: false)
    }

    /// Returns whether this row matches the live toolbar search query and quick filter scope.
    public func matches(searchText: String, scope: QueueFilterScope) -> Bool {
        matches(searchText: searchText, scope: scope, localization: nil)
    }

    /// Returns whether this row matches the live toolbar search query and quick filter scope,
    /// matching both English keywords and localized status, stage, and key labels.
    public func matches(
        searchText: String,
        scope: QueueFilterScope,
        localization: LocalizationStore?
    ) -> Bool {
        switch scope {
        case .all:
            break
        case .missingKey:
            guard keyState == .missing else { return false }
        case .notEncoded:
            guard status == .notEncoded else { return false }
        case .errors:
            guard status == .error else { return false }
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let lower = query.lowercased()

        if fileName.lowercased().contains(lower) { return true }
        if let version, version.lowercased().contains(lower) { return true }
        if status.rawValue.lowercased().contains(lower) { return true }
        if let detail, detail.lowercased().contains(lower) { return true }
        if status == .notEncoded && "not encoded".contains(lower) { return true }

        switch keyState {
        case .unknown:
            break
        case .present:
            if "ready bundled present".contains(lower) { return true }
            if let loc = localization,
               loc.gui("MAC_QUEUE_KEY_READY").lowercased().contains(lower) {
                return true
            }
        case .missing:
            if "missing".contains(lower) { return true }
            if let loc = localization,
               loc.gui("MAC_QUEUE_KEY_MISSING").lowercased().contains(lower) {
                return true
            }
        case .recovered:
            if "recovered".contains(lower) { return true }
            if let loc = localization,
               loc.gui("KEY_RECOVERED").lowercased().contains(lower) {
                return true
            }
        }

        if let loc = localization {
            if let statusKey = Self.statusLocalizationKey(for: status),
               loc.gui(statusKey).lowercased().contains(lower) {
                return true
            }
            if let stage,
               let stageKey = Self.stageLocalizationKey(for: stage),
               loc.gui(stageKey).lowercased().contains(lower) {
                return true
            }
        }

        return false
    }

    private static func statusLocalizationKey(for status: JobStatus) -> String? {
        switch status {
        case .pending: nil
        case .queued: "STATUS_QUEUED"
        case .running: "STATUS_RUNNING"
        case .done: "STATUS_DONE"
        case .notEncoded: "STATUS_NOT_ENCODED"
        case .skipped: "STATUS_SKIPPED"
        case .error: "STATUS_ERROR"
        case .cancelled: "STATUS_CANCELLED"
        }
    }

    private static func stageLocalizationKey(for stage: String) -> String? {
        switch stage {
        case EngineStage.demux.rawValue: "STAGE_DEMUX"
        case EngineStage.crack.rawValue: "STAGE_CRACK"
        case EngineStage.ffmpeg.rawValue: "STAGE_FFMPEG"
        case EngineStage.subtitles.rawValue: "STAGE_SUBTITLES"
        case EngineStage.download.rawValue: "STAGE_DOWNLOAD"
        default: nil
        }
    }
}
