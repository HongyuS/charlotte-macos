// SPDX-License-Identifier: GPL-3.0-only

import CharlotteResources
import Foundation

/// Atomic persistence store for locally recovered pre-7.1 cutscene keys (`recovered_keys.json`).
///
/// Mirrors upstream `MonsieurVerite/RecoveredKeys.cs`:
/// - Writes the same `{"list": [{"videoKey": <uint64>, "videos": ["<stem>"]}]} ` shape as `keys.json`.
/// - Groups cutscenes sharing the same `videoKey`, moves a stem if re-recorded under a new key,
///   and prunes empty groups.
/// - Preserves hand-edited groups with unexpected field types (e.g., string `"videoKey"`) without failing.
/// - Moves unreadable or non-object files aside to `<stem>.unreadable-yyyyMMdd-HHmmss.<ext>`
///   rather than silently overwriting them.
public struct RecoveredKeysStore: Sendable {
    public let fileURL: URL

    public init(paths: CharlottePaths = .resolve()) {
        self.fileURL = paths.recoveredKeysFileURL
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Records `stem` under `videoKey`, writing `recovered_keys.json` atomically.
    ///
    /// - Parameters:
    ///   - stem: Cutscene stem (filename without `.usm`).
    ///   - videoKey: Recovered 56-bit pre-7.1 `videoKey`.
    ///   - now: Timestamp used when naming a `.unreadable-*` backup file.
    /// - Returns: The backup URL if an existing unreadable file was moved aside, or `nil`.
    @discardableResult
    public func add(stem: String, videoKey: UInt64, now: Date = Date()) throws -> URL? {
        var (root, setAsideURL) = try loadRootObject(now: now)

        var list: [JSONValue]
        if case .array(let existingList) = root["list"] {
            list = existingList
        } else {
            list = []
        }

        var targetIndex: Int?
        for i in list.indices {
            guard case .object(var entry) = list[i],
                  case .array(var videos) = entry["videos"] else {
                continue
            }

            videos.removeAll { value in
                if case .string(let existingName) = value {
                    return existingName == stem
                }
                return false
            }

            entry["videos"] = .array(videos)
            list[i] = .object(entry)

            if case .uint64(let existingKey) = entry["videoKey"], existingKey == videoKey {
                targetIndex = i
            }
        }

        if let index = targetIndex {
            if case .object(var entry) = list[index],
               case .array(var videos) = entry["videos"] {
                videos.append(.string(stem))
                entry["videos"] = .array(videos)
                list[index] = .object(entry)
            }
        } else {
            list.append(
                .object([
                    "videoKey": .uint64(videoKey),
                    "videos": .array([.string(stem)]),
                ])
            )
        }

        list.removeAll { element in
            if case .object(let entry) = element,
               case .array(let videos) = entry["videos"] {
                return videos.isEmpty
            }
            return false
        }

        root["list"] = .array(list)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(JSONValue.object(root))
        try CharlotteFileOps.writeAtomically(encoded, to: fileURL)
        return setAsideURL
    }

    /// Looks up a previously recovered pre-7.1 `videoKey` for `stem` from `recovered_keys.json`.
    ///
    /// Missing or unreadable files safely return `nil` without modifying disk state.
    public func lookupVideoKey(forStem stem: String) -> UInt64? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let root) = decoded,
              case .array(let list) = root["list"] else {
            return nil
        }

        for element in list {
            guard case .object(let entry) = element,
                  case .uint64(let videoKey) = entry["videoKey"],
                  case .array(let videos) = entry["videos"] else {
                continue
            }
            for item in videos {
                if case .string(let name) = item, name == stem {
                    return videoKey
                }
            }
        }
        return nil
    }

    /// Looks up a previously recovered pre-7.1 combined ``CutsceneKeyRecord`` for `stem`.
    public func lookupDecryptionKey(forStem stem: String) -> CutsceneKeyRecord? {
        guard let videoKey = lookupVideoKey(forStem: stem) else {
            return nil
        }
        return CutsceneKeyRecord(
            combined: KeysCatalog.combinedKey(videoKey: videoKey, stem: stem),
            aesKey: nil
        )
    }

    // MARK: - Private Loading & Backup

    private func loadRootObject(now: Date) throws -> ([String: JSONValue], URL?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return ([:], nil)
        }

        let data = try Data(contentsOf: fileURL)
        if let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
           case .object(let root) = decoded {
            return (root, nil)
        }

        let setAside = makeSetAsideURL(now: now)
        try fm.moveItem(at: fileURL, to: setAside)
        return ([:], setAside)
    }

    private func makeSetAsideURL(now: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)

        let parent = fileURL.deletingLastPathComponent()
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let candidate = parent.appendingPathComponent("\(stem).unreadable-\(stamp)\(suffix)", isDirectory: false)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        return parent.appendingPathComponent(
            "\(stem).unreadable-\(stamp)-\(UUID().uuidString.prefix(6))\(suffix)",
            isDirectory: false
        )
    }
}

/// Lossless JSON value preserving exact 64-bit unsigned integer keys (avoiding IEEE-754 double truncation above 2^53).
internal enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case uint64(UInt64)
    case int64(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let uintValue = try? container.decode(UInt64.self) {
            self = .uint64(uintValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int64(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .uint64(let value):
            try container.encode(value)
        case .int64(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}
