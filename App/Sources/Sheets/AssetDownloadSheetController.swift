// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// On-demand download & SHA-256 verification sheet for upstream `cards/data/*` assets,
/// gated by the 8-stem `CardsManifest.requiresCardAssets(forStems:)` pre-flight check.
@MainActor
public final class AssetDownloadSheetController: NSWindowController {
    private let assetManager: AssetManager
    private let manifest: CardsManifest
    private let localization: LocalizationStore
    private let matchingStems: [String]
    private let allowContinueWithoutCards: Bool
    private let onComplete: (_ decision: MainStore.CardAssetPreflightDecision) -> Void

    private let titleLabel = NSTextField(labelWithString: "")
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let downloadButton = NSButton(title: "", target: nil, action: nil)
    private let skipCardsButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)

    private var downloadTask: Task<Void, Never>?
    private var didFinish = false

    public init(
        assetManager: AssetManager,
        manifest: CardsManifest,
        localization: LocalizationStore,
        matchingStems: [String],
        allowContinueWithoutCards: Bool,
        onComplete: @escaping (_ decision: MainStore.CardAssetPreflightDecision) -> Void
    ) {
        self.assetManager = assetManager
        self.manifest = manifest
        self.localization = localization
        self.matchingStems = matchingStems
        self.allowContinueWithoutCards = allowContinueWithoutCards
        self.onComplete = onComplete

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = localization.gui("MAC_CARDS_SHEET_WINDOW_TITLE")
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        buildUI(in: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present(asSheetOn parentWindow: NSWindow, autoStart: Bool = false) {
        guard let sheet = window else { return }
        parentWindow.beginSheet(sheet) { [weak self] _ in
            _ = self
        }
        if autoStart {
            startDownload()
        }
    }

    private func buildUI(in panel: NSPanel) {
        let root = NSView(frame: panel.contentLayoutRect)
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = root

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.stringValue = localization.gui("MAC_CARDS_SHEET_HEADER")

        let sizeText = CharlotteFormatters.formatSize(Int64(manifest.totalBytes))
        let cutsceneCount = assetManager.manifestSupportedCutsceneCount
        let stemList = matchingStems.isEmpty
            ? localization.gui("MAC_CARDS_SHEET_ALL_CUTSCENES", values: ["count": String(cutsceneCount)])
            : matchingStems.joined(separator: ", ")
        descriptionLabel.font = .systemFont(ofSize: 12)
        descriptionLabel.textColor = .secondaryLabelColor
        descriptionLabel.stringValue = localization.gui("MAC_CARDS_SHEET_DESCRIPTION", values: [
            "size": sizeText,
            "stems": stemList,
        ])

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = localization.gui("MAC_CARDS_SHEET_READY", values: [
            "cutscenes": String(cutsceneCount),
            "files": String(manifest.files.count),
            "size": sizeText,
        ])

        cancelButton.title = localization.gui("CANCEL")
        cancelButton.bezelStyle = .push
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed(_:))

        skipCardsButton.title = localization.gui("MAC_CARDS_SHEET_CONTINUE_WITHOUT")
        skipCardsButton.bezelStyle = .push
        skipCardsButton.isHidden = !allowContinueWithoutCards
        skipCardsButton.target = self
        skipCardsButton.action = #selector(skipCardsPressed(_:))

        downloadButton.title = localization.gui("MAC_CARDS_SHEET_DOWNLOAD")
        downloadButton.bezelStyle = .push
        downloadButton.tintProminence = .primary
        downloadButton.keyEquivalent = "\r"
        downloadButton.target = self
        downloadButton.action = #selector(downloadPressed(_:))

        let buttons = NSStackView(views: [skipCardsButton, NSView(), cancelButton, downloadButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8

        let stack = NSStackView(views: [titleLabel, descriptionLabel, progressBar, statusLabel, buttons])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func startDownload() {
        guard downloadTask == nil else { return }
        downloadButton.isEnabled = false
        skipCardsButton.isEnabled = false

        let manager = assetManager
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let stream = manager.installCardAssetsStream()
            for await state in stream {
                self.applyTransferState(state)
            }
            self.downloadTask = nil
        }
    }

    private func applyTransferState(_ state: AssetTransferState) {
        switch state {
        case .idle:
            break
        case .checking:
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_CHECKING")
            statusLabel.textColor = .secondaryLabelColor
        case .downloading(let received, let expected):
            if let expected, expected > 0 {
                progressBar.stopAnimation(nil)
                progressBar.isIndeterminate = false
                progressBar.doubleValue = min(max(Double(received) / Double(expected), 0), 1)
                statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_DOWNLOADING_KNOWN", values: [
                    "received": CharlotteFormatters.formatSize(received),
                    "expected": CharlotteFormatters.formatSize(expected),
                ])
            } else {
                progressBar.isIndeterminate = true
                progressBar.startAnimation(nil)
                statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_DOWNLOADING_UNKNOWN", values: [
                    "received": CharlotteFormatters.formatSize(received),
                ])
            }
        case .extracting:
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_EXTRACTING")
        case .verifying(let verified, let total):
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            progressBar.doubleValue = total > 0 ? Double(verified) / Double(total) : 1.0
            statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_VERIFYING", values: [
                "verified": String(verified),
                "total": String(total),
            ])
        case .installed(_, let bytes):
            progressBar.stopAnimation(nil)
            progressBar.isIndeterminate = false
            progressBar.doubleValue = 1.0
            statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_INSTALLED", values: [
                "size": CharlotteFormatters.formatSize(bytes),
            ])
            statusLabel.textColor = CharlotteTheme.success
            finish(with: .proceedWithCards)
        case .cancelled:
            progressBar.stopAnimation(nil)
            statusLabel.stringValue = localization.gui("MAC_CARDS_STATE_CANCELLED")
            downloadButton.isEnabled = true
            skipCardsButton.isEnabled = true
        case .failed(let message):
            progressBar.stopAnimation(nil)
            statusLabel.stringValue = message
            statusLabel.textColor = CharlotteTheme.error
            downloadButton.isEnabled = true
            skipCardsButton.isEnabled = true
        }
    }

    @objc private func downloadPressed(_ sender: Any?) {
        startDownload()
    }

    @objc private func skipCardsPressed(_ sender: Any?) {
        downloadTask?.cancel()
        finish(with: .proceedWithoutCards)
    }

    @objc private func cancelPressed(_ sender: Any?) {
        downloadTask?.cancel()
        finish(with: .cancel)
    }

    public func finish(with decision: MainStore.CardAssetPreflightDecision) {
        guard !didFinish else { return }
        didFinish = true
        guard let sheet = window else {
            onComplete(decision)
            return
        }
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.close()
        }
        onComplete(decision)
    }
}
