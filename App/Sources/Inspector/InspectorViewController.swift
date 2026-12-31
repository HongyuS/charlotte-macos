// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Full-height right-side macOS 27 Inspector (`NSSplitViewItem(inspectorWithViewController:)`).
///
/// Displays queue overview when empty, rich single-cutscene metadata & quick actions (including
/// copyable decryption key, cached subtitle pills, font & 8-stem name-card readiness, output path
/// preview, and amber `Not encoded` Re-encode action), or multi-selection breakdown.
@MainActor
public final class InspectorViewController: NSViewController {
    public let store: MainStore

    public var onRequestManualKey: ((_ item: QueueItem) -> Void)?
    public var onRequestDownloadCards: (() -> Void)?
    public var onRequestRevealOutput: ((_ item: QueueItem) -> Void)?

    private let scrollView = NSScrollView()
    private let contentStack = NSStackView()
    private var observerIDs: [UUID] = []
    private var retainedButtonTargets: [MenuClosureTarget] = []

    public init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let docContainer = FlippedInspectorView()
        docContainer.translatesAutoresizingMaskIntoConstraints = false

        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 20, right: 16)

        docContainer.addSubview(contentStack)
        scrollView.documentView = docContainer
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            docContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docContainer.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            docContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            docContainer.widthAnchor.constraint(equalTo: scrollView.widthAnchor),

            contentStack.leadingAnchor.constraint(equalTo: docContainer.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: docContainer.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: docContainer.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: docContainer.bottomAnchor),
        ])

        bindStore()
        rebuildInspector()
    }

    public func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    private func bindStore() {
        observerIDs.append(store.observeSelection { [weak self] in self?.rebuildInspector() })
        observerIDs.append(store.observeQueue { [weak self] in self?.rebuildInspector() })
        observerIDs.append(store.observeSettings { [weak self] in self?.rebuildInspector() })
        observerIDs.append(store.observeRunState { [weak self] in self?.rebuildInspector() })
        observerIDs.append(store.observeLocale { [weak self] _ in self?.rebuildInspector() })
    }

    private func rebuildInspector() {
        retainedButtonTargets.removeAll(keepingCapacity: true)
        for arranged in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        let selected = store.selectedItems
        if selected.isEmpty {
            buildEmptyOverview()
        } else if selected.count == 1 {
            buildSingleItemInspector(selected[0])
        } else {
            buildMultiItemInspector(selected)
        }
    }

    // MARK: - Empty Selection Overview

    private func buildEmptyOverview() {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor

        let title = makeLabel("No Selection", size: 14, weight: .semibold, color: .secondaryLabelColor)
        let subtitle = makeLabel("Select a cutscene in the queue to inspect metadata, keys, subtitles, and output details.", size: 12, color: .tertiaryLabelColor, wraps: true)

        contentStack.addArrangedSubview(icon)
        contentStack.addArrangedSubview(title)
        contentStack.addArrangedSubview(subtitle)
        contentStack.addArrangedSubview(makeSeparator())

        let totalBytes = store.allItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let readyKeys = store.allItems.filter { $0.keyState == .present || $0.keyState == .recovered }.count
        let missingKeys = store.allItems.filter { $0.keyState == .missing }.count
        let notEncoded = store.notEncodedItems.count
        let errors = store.failedItems.count

        contentStack.addArrangedSubview(makeSectionHeader("QUEUE OVERVIEW"))
        contentStack.addArrangedSubview(makeKeyValueRow("Files", "\(store.allItems.count)"))
        contentStack.addArrangedSubview(makeKeyValueRow("Checked for Batch", "\(store.checkedItems.count)"))
        contentStack.addArrangedSubview(makeKeyValueRow("Total Size", CharlotteFormatters.formatSize(totalBytes)))
        contentStack.addArrangedSubview(makeKeyValueRow("Keys Ready", "\(readyKeys)"))
        contentStack.addArrangedSubview(makeKeyValueRow("Missing Keys", "\(missingKeys)"))
        if notEncoded > 0 {
            contentStack.addArrangedSubview(makeKeyValueRow(store.localization.gui("STATUS_NOT_ENCODED"), "\(notEncoded)", valueColor: CharlotteTheme.warning))
        }
        if errors > 0 {
            contentStack.addArrangedSubview(makeKeyValueRow(store.localization.gui("STATUS_ERROR"), "\(errors)", valueColor: CharlotteTheme.error))
        }
    }

    // MARK: - Single Cutscene Inspector

    private func buildSingleItemInspector(_ item: QueueItem) {
        let loc = store.localization

        // Header
        let nameLabel = makeLabel(item.fileName, size: 14, weight: .semibold, color: .labelColor, wraps: true, selectable: true)
        contentStack.addArrangedSubview(nameLabel)

        let statusBadge = StatusCellView()
        statusBadge.configure(status: item.status, stage: item.stage, detail: item.detail, localization: loc)
        if item.status != .pending {
            contentStack.addArrangedSubview(statusBadge)
        }

        if item.hasProgress {
            let pct = Int((item.progress * 100).rounded())
            contentStack.addArrangedSubview(makeKeyValueRow("Progress", "\(pct)%"))
        }

        // Amber NotEncoded banner + one-click Re-encode (Overwrite)
        if item.status == .notEncoded {
            let note = makeLabel(
                loc.gui("NOT_ENCODED_DETAIL"),
                size: 11.5,
                weight: .medium,
                color: CharlotteTheme.warning,
                wraps: true
            )
            contentStack.addArrangedSubview(note)
            let reencodeBtn = makeButton("Re-encode (Overwrite)", symbol: "arrow.trianglehead.2.clockwise.rotate.90", enabled: store.canRunEngine) { [weak self] in
                self?.store.reencodeOverwrite(items: [item])
            }
            contentStack.addArrangedSubview(reencodeBtn)
        }

        contentStack.addArrangedSubview(makeSeparator())

        // File Metadata
        contentStack.addArrangedSubview(makeSectionHeader("FILE"))
        contentStack.addArrangedSubview(makeKeyValueRow("Size", CharlotteFormatters.formatSize(item.sizeBytes)))
        contentStack.addArrangedSubview(makeKeyValueRow("Version", item.version ?? (item.isProbed ? "?" : "Not probed")))
        contentStack.addArrangedSubview(makeKeyValueRow("Cipher", item.streamCipher ? "AES-128-CTR (7.1+)" : "CRI XOR (Pre-7.1)"))
        contentStack.addArrangedSubview(makeLabel(item.url.path, size: 11, color: .secondaryLabelColor, monospace: true, wraps: true, selectable: true))

        let pathActions = NSStackView(views: [
            makeButton("Reveal Source", symbol: "folder", enabled: FileManager.default.fileExists(atPath: item.url.path)) {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            },
            makeButton("Copy Path", symbol: "doc.on.doc", enabled: true) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            },
        ])
        pathActions.orientation = .horizontal
        pathActions.spacing = 6
        contentStack.addArrangedSubview(pathActions)

        contentStack.addArrangedSubview(makeSeparator())

        // Decryption Key
        contentStack.addArrangedSubview(makeSectionHeader("DECRYPTION KEY"))
        let keyStatusText: String
        switch item.keyState {
        case .unknown: keyStatusText = "Not probed"
        case .present: keyStatusText = "keys.json"
        case .missing: keyStatusText = "Missing"
        case .recovered: keyStatusText = loc.gui("KEY_RECOVERED")
        }
        contentStack.addArrangedSubview(makeKeyValueRow("Source", keyStatusText))

        if let key = item.videoKey {
            contentStack.addArrangedSubview(makeLabel(key, size: 11.5, color: .labelColor, monospace: true, wraps: true, selectable: true))
        }

        var keyButtons: [NSView] = []
        if let key = item.videoKey {
            keyButtons.append(makeButton(loc.gui("COPY_VIDEO_KEY"), symbol: "doc.on.doc", enabled: true) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(key, forType: .string)
            })
        }
        if !item.streamCipher && item.keyState == .missing {
            keyButtons.append(makeButton(loc.gui("RECOVER_KEY"), symbol: "key.viewfinder", enabled: store.canRunEngine) { [weak self] in
                self?.store.recoverKeys(for: [item])
            })
        }
        keyButtons.append(makeButton(loc.gui("SET_KEY_MANUALLY"), symbol: "key", enabled: store.canRunEngine) { [weak self] in
            self?.onRequestManualKey?(item)
        })
        let keyActions = NSStackView(views: keyButtons)
        keyActions.orientation = .vertical
        keyActions.alignment = .leading
        keyActions.spacing = 6
        contentStack.addArrangedSubview(keyActions)

        contentStack.addArrangedSubview(makeSeparator())

        // Subtitles, Fonts & Name Cards
        contentStack.addArrangedSubview(makeSectionHeader("SUBTITLES & ASSETS"))
        let subs = item.subtitles ?? []
        if item.subtitles == nil {
            contentStack.addArrangedSubview(makeLabel("Subtitles not probed yet.", size: 11.5, color: .tertiaryLabelColor))
        } else if subs.isEmpty {
            contentStack.addArrangedSubview(makeLabel(loc.gui("NO_SUBTITLES_TIP"), size: 11.5, color: .tertiaryLabelColor, wraps: true))
        } else {
            let defaultCode = store.settings.options.defaultSubtitle.rawValue
            let pillContainer = makeSubtitlePills(codes: subs, highlightCode: defaultCode)
            contentStack.addArrangedSubview(pillContainer)
        }

        let cachedFonts = store.fontManager.validatedCachedFonts()
        let fontSummary = GameFontKind.allCases.map { kind in
            "\(kind.fileName) \(cachedFonts[kind] != nil ? "✓" : "✕")"
        }.joined(separator: " · ")
        contentStack.addArrangedSubview(makeKeyValueRow("Fonts", fontSummary))

        if item.hasNameCard {
            let cardInstalled = FileManager.default.fileExists(
                atPath: store.paths.cardsDataDirectory
                    .appendingPathComponent("\(SubtitleSyncManager.stripGenderSuffix(item.stem)).json")
                    .path
            )
            contentStack.addArrangedSubview(makeKeyValueRow(
                "Name Card",
                cardInstalled ? "Ready" : "Assets not downloaded",
                valueColor: cardInstalled ? CharlotteTheme.success : CharlotteTheme.warning
            ))
            if !cardInstalled {
                contentStack.addArrangedSubview(makeButton("Download Card Assets…", symbol: "arrow.down.circle", enabled: !store.isBusy) { [weak self] in
                    self?.onRequestDownloadCards?()
                })
            }
        } else {
            contentStack.addArrangedSubview(makeKeyValueRow("Name Card", "None for this cutscene"))
        }

        contentStack.addArrangedSubview(makeSeparator())

        // Output Preview
        contentStack.addArrangedSubview(makeSectionHeader("OUTPUT"))
        let predicted = item.predictedOutputURL(
            outputDirectory: store.resolvedOutputDirectoryURL,
            flatOutput: store.settings.options.flatOutput
        )
        let displayOutputPath = item.outputPath ?? predicted.path
        let existsOnDisk = FileManager.default.fileExists(atPath: displayOutputPath)
        contentStack.addArrangedSubview(makeLabel(displayOutputPath, size: 11, color: .secondaryLabelColor, monospace: true, wraps: true, selectable: true))
        contentStack.addArrangedSubview(makeKeyValueRow(
            "Status",
            existsOnDisk
                ? (store.settings.options.skipExisting ? "Exists (will skip)" : "Exists (will overwrite)")
                : "Ready to write"
        ))
        if existsOnDisk {
            contentStack.addArrangedSubview(makeButton("Reveal Output in Finder", symbol: "folder", enabled: true) { [weak self] in
                self?.onRequestRevealOutput?(item)
            })
        }

        // Diagnostics (Error / Skipped)
        if let detail = item.detail, !detail.isEmpty, item.status == .error || item.status == .skipped {
            contentStack.addArrangedSubview(makeSeparator())
            contentStack.addArrangedSubview(makeSectionHeader("DIAGNOSTICS"))
            contentStack.addArrangedSubview(makeLabel(
                detail,
                size: 11.5,
                color: item.status == .error ? CharlotteTheme.error : .secondaryLabelColor,
                wraps: true,
                selectable: true
            ))
            if item.status == .error {
                contentStack.addArrangedSubview(makeButton(loc.gui("RETRY_FAILED"), symbol: "arrow.clockwise", enabled: store.canRunEngine) { [weak self] in
                    self?.store.startConversion(items: [item])
                })
            }
        }
    }

    // MARK: - Multi-Selection Inspector

    private func buildMultiItemInspector(_ items: [QueueItem]) {
        let totalSize = items.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let checkedCount = items.filter(\.isChecked).count
        let streamCount = items.filter(\.streamCipher).count
        let missingKeys = items.filter { $0.keyState == .missing }.count
        let notEncoded = items.filter { $0.status == .notEncoded }

        contentStack.addArrangedSubview(makeLabel("\(items.count) Cutscenes Selected", size: 14, weight: .semibold))
        contentStack.addArrangedSubview(makeLabel(CharlotteFormatters.formatSize(totalSize), size: 12, color: .secondaryLabelColor))
        contentStack.addArrangedSubview(makeSeparator())

        contentStack.addArrangedSubview(makeSectionHeader("BREAKDOWN"))
        contentStack.addArrangedSubview(makeKeyValueRow("Checked for Batch", "\(checkedCount) / \(items.count)"))
        contentStack.addArrangedSubview(makeKeyValueRow("Pre-7.1 / 7.1+", "\(items.count - streamCount) / \(streamCount)"))
        contentStack.addArrangedSubview(makeKeyValueRow("Missing Keys", "\(missingKeys)"))
        if !notEncoded.isEmpty {
            contentStack.addArrangedSubview(makeKeyValueRow(store.localization.gui("STATUS_NOT_ENCODED"), "\(notEncoded.count)", valueColor: CharlotteTheme.warning))
        }

        contentStack.addArrangedSubview(makeSeparator())

        let startBtn = makeButton("Start These \(items.count) Files", symbol: "play.fill", enabled: store.canRunEngine) { [weak self] in
            self?.store.startConversion(items: items)
        }
        contentStack.addArrangedSubview(startBtn)

        if !notEncoded.isEmpty {
            let reencodeBtn = makeButton("Re-encode Not Encoded (\(notEncoded.count))", symbol: "arrow.trianglehead.2.clockwise.rotate.90", enabled: store.canRunEngine) { [weak self] in
                self?.store.reencodeOverwrite(items: notEncoded)
            }
            contentStack.addArrangedSubview(reencodeBtn)
        }

        let toggleBatchBtn = makeButton(
            checkedCount < items.count ? "Check Selected for Batch" : "Uncheck Selected",
            symbol: checkedCount < items.count ? "checkmark.square" : "square",
            enabled: !store.isRunningJobs
        ) { [weak self] in
            guard let self else { return }
            let target = checkedCount < items.count
            for item in items {
                self.store.setChecked(target, forItemID: item.id)
            }
        }
        contentStack.addArrangedSubview(toggleBatchBtn)
    }

    // MARK: - UI Helpers

    private func makeSubtitlePills(codes: [String], highlightCode: String) -> NSView {
        let rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 4

        let perRow = 5
        var idx = 0
        while idx < codes.count {
            let slice = codes[idx..<min(idx + perRow, codes.count)]
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 4
            for code in slice {
                let isDefault = (code.uppercased() == highlightCode.uppercased())
                let pill = NSView()
                pill.wantsLayer = true
                pill.layer?.cornerRadius = 6
                pill.layer?.backgroundColor = isDefault
                    ? CharlotteTheme.pillBackground(for: CharlotteTheme.accent).cgColor
                    : NSColor.quaternaryLabelColor.cgColor

                let lbl = NSTextField(labelWithString: code)
                lbl.translatesAutoresizingMaskIntoConstraints = false
                lbl.font = .monospacedSystemFont(ofSize: 10.5, weight: isDefault ? .semibold : .regular)
                lbl.textColor = isDefault ? CharlotteTheme.accent : .secondaryLabelColor
                pill.addSubview(lbl)
                NSLayoutConstraint.activate([
                    lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
                    lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
                    lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
                    lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
                ])
                row.addArrangedSubview(pill)
            }
            rowsStack.addArrangedSubview(row)
            idx += perRow
        }
        return rowsStack
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        return label
    }

    private func makeLabel(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor,
        monospace: Bool = false,
        wraps: Bool = false,
        selectable: Bool = false
    ) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = monospace ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.isSelectable = selectable
        return label
    }

    private func makeKeyValueRow(_ key: String, _ value: String, valueColor: NSColor = .labelColor) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.distribution = .fill
        row.spacing = 8

        let kLabel = makeLabel(key, size: 11.5, color: .secondaryLabelColor)
        kLabel.setContentHuggingPriority(.required, for: .horizontal)

        let vLabel = makeLabel(value, size: 11.5, weight: .medium, color: valueColor, wraps: true, selectable: true)
        vLabel.alignment = .right

        row.addArrangedSubview(kLabel)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(vLabel)
        let widthConstraint = row.widthAnchor.constraint(equalToConstant: 238)
        widthConstraint.priority = .defaultLow
        widthConstraint.isActive = true
        return row
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        let widthConstraint = box.widthAnchor.constraint(equalToConstant: 238)
        widthConstraint.priority = .defaultLow
        widthConstraint.isActive = true
        return box
    }

    private func makeButton(
        _ title: String,
        symbol: String,
        enabled: Bool,
        action: @escaping @MainActor () -> Void
    ) -> NSButton {
        let target = MenuClosureTarget(handler: action)
        let btn = NSButton(title: title, target: target, action: #selector(MenuClosureTarget.invoke))
        btn.bezelStyle = .push
        btn.controlSize = .small
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        btn.imagePosition = .imageLeading
        btn.isEnabled = enabled
        retainedButtonTargets.append(target)
        return btn
    }
}

private final class FlippedInspectorView: NSView {
    override var isFlipped: Bool { true }
}
