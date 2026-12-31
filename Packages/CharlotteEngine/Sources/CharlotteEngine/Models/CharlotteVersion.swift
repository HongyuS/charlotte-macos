// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Canonical Charlotte for macOS engine and CLI version metadata.
public enum CharlotteVersion {
    /// Upstream parity version reported by `charlotte-cli --version` and `session_start` events.
    public static let current = "3.0.2"

    /// Formatted `--version` banner matching upstream `main.py`.
    public static var banner: String {
        "Charlotte \(current)."
    }
}
