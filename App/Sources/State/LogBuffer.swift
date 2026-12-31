// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import Foundation

/// Single timestamped line stored in the UI log drawer's ring buffer.
public struct LogEntry: Sendable, Equatable {
    public let sequenceID: UInt64
    public let timestamp: Date
    public let level: LogLevel
    public let message: String

    public init(sequenceID: UInt64, timestamp: Date = Date(), level: LogLevel, message: String) {
        self.sequenceID = sequenceID
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }

    public var formattedLine: String {
        "\(Self.timeString(from: timestamp))  \(message)"
    }

    private static func timeString(from date: Date) -> String {
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute, .second], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

/// Fixed-capacity ring buffer (2,000 lines) with monotonic sequence IDs for O(1) incremental `NSTextView` appends.
public struct LogBuffer: Sendable {
    public static let defaultCapacity = 2_000

    public let capacity: Int
    public private(set) var entries: [LogEntry] = []
    public private(set) var nextSequenceID: UInt64 = 1

    public init(capacity: Int = LogBuffer.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.entries.reserveCapacity(min(self.capacity, 256))
    }

    @discardableResult
    public mutating func append(level: LogLevel, message: String, timestamp: Date = Date()) -> LogEntry {
        let entry = LogEntry(
            sequenceID: nextSequenceID,
            timestamp: timestamp,
            level: level,
            message: message
        )
        nextSequenceID &+= 1
        entries.append(entry)
        if entries.count > capacity {
            let overflow = entries.count - capacity
            entries.removeFirst(overflow)
        }
        return entry
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: true)
    }

    /// Returns only entries added after `lastSequenceID` for O(1) incremental rendering.
    public func entries(after lastSequenceID: UInt64) -> [LogEntry] {
        guard let last = entries.last, last.sequenceID > lastSequenceID else {
            return []
        }
        if let first = entries.first, first.sequenceID > lastSequenceID {
            return entries
        }
        // Binary search on strictly increasing sequenceID.
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].sequenceID <= lastSequenceID {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return Array(entries[low...])
    }

    public var count: Int {
        entries.count
    }

    public var allFormattedText: String {
        entries.map(\.formattedLine).joined(separator: "\n")
    }
}
