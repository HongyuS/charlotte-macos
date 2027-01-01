// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// Native macOS `NSAlert` presenters preserving upstream behavioral edge cases.
@MainActor
public enum AlertPresenters {
    /// Presents the Missing Game Fonts warning with a `Don't show again` suppression checkbox.
    ///
    /// Preserves upstream `MessageDialog.xaml.cs:76-80`: checking `Don't show again` ALWAYS persists
    /// `settings.warnAboutMissingFonts = false` **even when the user clicks Cancel**.
    public static func presentMissingFontsAlert(
        on window: NSWindow,
        missingFonts: Set<GameFontKind>,
        store: MainStore
    ) async -> Bool {
        let loc = store.localization
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = loc.gui("FONTS_MISSING_TITLE")

        let missingNames = missingFonts.map(\.fileName).sorted().joined(separator: ", ")
        let missingLine = loc.gui("MAC_ALERT_MISSING_FONTS_LIST", values: ["fonts": missingNames])
        let sourceHint = "<GameFolder>/GenshinImpact_Data/StreamingAssets/MiHoYoSDKRes/HttpServerResources/font"
        let detail = loc.gui("FONTS_MISSING_DETAIL", values: [
            "source": sourceHint,
            "target": store.paths.fontsDirectory.path,
        ])
        alert.informativeText = "\(loc.gui("FONTS_MISSING_MESSAGE"))\n\n\(missingLine)\n\(detail)"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = loc.gui("DONT_SHOW_AGAIN")
        alert.addButton(withTitle: loc.gui("CONTINUE"))
        alert.addButton(withTitle: loc.gui("CANCEL"))

        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                Task { @MainActor in
                    // MANDATORY PARITY RULE: persist suppression checkbox even on Cancel!
                    if alert.suppressionButton?.state == .on {
                        store.setWarnAboutMissingFonts(false)
                    }
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }
    }

    /// Presents a synchronous/modal confirmation when quitting while a conversion or crack run is active.
    public static func confirmQuitWhileRunning(
        on window: NSWindow?,
        localization: LocalizationStore
    ) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localization.gui("QUIT_TITLE")
        alert.informativeText = localization.gui("QUIT_MESSAGE")

        let exitButton = alert.addButton(withTitle: localization.gui("EXIT"))
        exitButton.hasDestructiveAction = true
        alert.addButton(withTitle: localization.gui("KEEP_RUNNING"))

        let response = alert.runModal()
        return response == .alertFirstButtonReturn
    }

    /// Presents a confirmed reset-to-defaults sheet on the Settings window.
    public static func confirmResetToDefaults(
        on window: NSWindow,
        localization: LocalizationStore,
        onConfirm: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localization.gui("RESET_TO_DEFAULTS")
        alert.informativeText = localization.gui("MAC_ALERT_RESET_DEFAULTS_BODY")
        let resetBtn = alert.addButton(withTitle: localization.gui("RESET_TO_DEFAULTS"))
        resetBtn.hasDestructiveAction = true
        alert.addButton(withTitle: localization.gui("CANCEL"))

        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                Task { @MainActor in
                    onConfirm()
                }
            }
        }
    }

    /// Presents a warning sheet naming any selected folder(s) lacking `GenshinImpact_Data` or `YuanShen_Data`.
    public static func presentInvalidGameFoldersAlert(
        on window: NSWindow,
        invalidURLs: [URL],
        localization: LocalizationStore
    ) {
        guard !invalidURLs.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localization.gui("MAC_GAME_INVALID_FOLDER_TITLE")
        let lines = invalidURLs.map { url in
            localization.gui("MAC_GAME_INVALID_FOLDER_BODY", values: [
                "name": url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
            ])
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: localization.gui("OK"))
        alert.beginSheetModal(for: window) { _ in }
    }
}
