// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin

// Suppress SIGPIPE before AppKit initializes so writing to a closed FFmpeg pipe never crashes the GUI.
_ = Darwin.signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
