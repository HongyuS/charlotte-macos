// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Full-height right-side macOS 27 Inspector (`NSSplitViewItem(inspectorWithViewController:)`).
///
/// Displays queue overview when empty, compact single-cutscene metadata & quick actions (with
/// masked-by-default decryption keys and an inline reveal toggle, cached subtitle pills, conditional
/// missing-font warning, 8-stem name-card readiness, single-line middle-truncated source/output
/// paths with inline Reveal/Copy controls, and amber `Not encoded` Re-encode action), or
/// multi-selection breakdown. Preserves scroll position and key-reveal state across live run ticks.
@MainActor
public final class InspectorViewController: NSViewController {
    private enum RenderedMode: Equatable {
        case none
        case empty
        case single(UUID)
        case multi(Set<UUID>)
    }

    @MainActor
    private final class SingleItemRefs {
        let itemID: UUID
        let statusBadgeContainer: NSView
        let statusBadge: InspectorStatusBadgeView
        let progressContainer: NSView
        let progressBar: NSProgressIndicator
        let progressPercentLabel: NSTextField
        let notEncodedContainer: NSView
        let reencodeButton: NSButton
        let versionValueLabel: NSTextField
        let cipherValueLabel: NSTextField
        let sourceRevealButton: NSButton
        let keySourceValueLabel: NSTextField
        let keyPillContainer: NSView
        let keyValueLabel: NSTextField
        let keyRevealButton: NSButton
        let copyKeyRow: NSView
        let copyKeyButton: NSButton
        let recoverKeyRow: NSView
        let recoverKeyButton: NSButton
        let setKeyButton: NSButton
        let downloadCardsButton: NSButton?
        let outputPathLabel: NSTextField
        let outputRevealButton: NSButton
        let outputStatusValueLabel: NSTextField
        let diagnosticsSeparator: NSBox
        let diagnosticsContainer: NSView
        let diagnosticsLabel: NSTextField
        let retryRow: NSView
        let retryButton: NSButton

        var renderedSubtitles: [String]?
        var renderedDefaultSubtitle: SubtitleLanguage
        var renderedMissingFonts: [GameFontKind]
        var renderedHasNameCard: Bool
        var renderedCardInstalled: Bool

        init(
            itemID: UUID,
            statusBadgeContainer: NSView,
            statusBadge: InspectorStatusBadgeView,
            progressContainer: NSView,
            progressBar: NSProgressIndicator,
            progressPercentLabel: NSTextField,
            notEncodedContainer: NSView,
            reencodeButton: NSButton,
            versionValueLabel: NSTextField,
            cipherValueLabel: NSTextField,
            sourceRevealButton: NSButton,
            keySourceValueLabel: NSTextField,
            keyPillContainer: NSView,
            keyValueLabel: NSTextField,
            keyRevealButton: NSButton,
            copyKeyRow: NSView,
            copyKeyButton: NSButton,
            recoverKeyRow: NSView,
            recoverKeyButton: NSButton,
            setKeyButton: NSButton,
            downloadCardsButton: NSButton?,
            outputPathLabel: NSTextField,
            outputRevealButton: NSButton,
            outputStatusValueLabel: NSTextField,
            diagnosticsSeparator: NSBox,
            diagnosticsContainer: NSView,
            diagnosticsLabel: NSTextField,
            retryRow: NSView,
            retryButton: NSButton,
            renderedSubtitles: [String]?,
            renderedDefaultSubtitle: SubtitleLanguage,
            renderedMissingFonts: [GameFontKind],
            renderedHasNameCard: Bool,
            renderedCardInstalled: Bool
        ) {
            self.itemID = itemID
            self.statusBadgeContainer = statusBadgeContainer
            self.statusBadge = statusBadge
            self.progressContainer = progressContainer
            self.progressBar = progressBar
            self.progressPercentLabel = progressPercentLabel
            self.notEncodedContainer = notEncodedContainer
            self.reencodeButton = reencodeButton
            self.versionValueLabel = versionValueLabel
            self.cipherValueLabel = cipherValueLabel
            self.sourceRevealButton = sourceRevealButton
            self.keySourceValueLabel = keySourceValueLabel
            self.keyPillContainer = keyPillContainer
            self.keyValueLabel = keyValueLabel
            self.keyRevealButton = keyRevealButton
            self.copyKeyRow = copyKeyRow
            self.copyKeyButton = copyKeyButton
            self.recoverKeyRow = recoverKeyRow
            self.recoverKeyButton = recoverKeyButton
            self.setKeyButton = setKeyButton
            self.downloadCardsButton = downloadCardsButton
            self.outputPathLabel = outputPathLabel
            self.outputRevealButton = outputRevealButton
            self.outputStatusValueLabel = outputStatusValueLabel
            self.diagnosticsSeparator = diagnosticsSeparator
            self.diagnosticsContainer = diagnosticsContainer
            self.diagnosticsLabel = diagnosticsLabel
            self.retryRow = retryRow
            self.retryButton = retryButton
            self.renderedSubtitles = renderedSubtitles
            self.renderedDefaultSubtitle = renderedDefaultSubtitle
            self.renderedMissingFonts = renderedMissingFonts
            self.renderedHasNameCard = renderedHasNameCard
            self.renderedCardInstalled = renderedCardInstalled
        }
    }

    private static let maskedKeyDisplay = "••••••••••••"

    public let store: MainStore

    public var onRequestManualKey: ((_ item: QueueItem) -> Void)?
    public var onRequestDownloadCards: (() -> Void)?
    public var onRequestRevealOutput: ((_ item: QueueItem) -> Void)?

    private let scrollView = NSScrollView()
    private let contentStack = NSStackView()
    private var observerIDs: [UUID] = []
    private var retainedButtonTargets: [MenuClosureTarget] = []

    private var renderedMode: RenderedMode = .none
    private var renderedLocale: SupportedLocale?
    private var isKeyRevealed: Bool = false
    private var singleItemRefs: SingleItemRefs?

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
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 20, right: 16)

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

            contentStack.leadingAnchor.constraint(equalTo: docContainer.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: docContainer.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: docContainer.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: docContainer.bottomAnchor),
        ])

        bindStore()
        syncInspector()
    }

    public func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    private func bindStore() {
        observerIDs.append(store.observeSelection { [weak self] in self?.syncInspector() })
        observerIDs.append(store.observeQueue { [weak self] in self?.syncInspector() })
        observerIDs.append(store.observeSettings { [weak self] in self?.syncInspector() })
        observerIDs.append(store.observeRunState { [weak self] in self?.syncInspector() })
        observerIDs.append(store.observeProgress { [weak self] itemID, _, _, _ in
            self?.handleLiveProgressTick(itemID: itemID)
        })
        observerIDs.append(store.observeLocale { [weak self] _ in self?.syncInspector() })
    }

    // MARK: - Differential Refresh & Scroll Preservation

    private func currentTargetMode(for selected: [QueueItem]) -> RenderedMode {
        if selected.isEmpty { return .empty }
        if selected.count == 1 { return .single(selected[0].id) }
        return .multi(Set(selected.map(\.id)))
    }

    private func syncInspector() {
        let selected = store.selectedItems
        let newMode = currentTargetMode(for: selected)
        let currentLocale = store.localization.currentLocale

        let selectionChanged = (newMode != renderedMode)
        let localeChanged = (renderedLocale != currentLocale)

        if selectionChanged {
            isKeyRevealed = false
            rebuildInspector(selected: selected, mode: newMode, locale: currentLocale, preserveScroll: false)
            return
        }

        if localeChanged {
            rebuildInspector(selected: selected, mode: newMode, locale: currentLocale, preserveScroll: true)
            return
        }

        if case .single(let itemID) = newMode,
           let refs = singleItemRefs,
           refs.itemID == itemID,
           let item = selected.first {
            let missingFonts = missingRequiredGameFonts()
            let cardInstalled = isNameCardInstalled(for: item)
            let structureChanged =
                item.subtitles != refs.renderedSubtitles
                || store.settings.options.defaultSubtitle != refs.renderedDefaultSubtitle
                || missingFonts != refs.renderedMissingFonts
                || item.hasNameCard != refs.renderedHasNameCard
                || cardInstalled != refs.renderedCardInstalled

            if structureChanged {
                rebuildInspector(selected: selected, mode: newMode, locale: currentLocale, preserveScroll: true)
            } else {
                updateSingleItemInPlace(item, refs: refs)
            }
            return
        }

        rebuildInspector(selected: selected, mode: newMode, locale: currentLocale, preserveScroll: true)
    }

    private func handleLiveProgressTick(itemID: UUID) {
        guard case .single(let activeID) = renderedMode,
              activeID == itemID,
              let refs = singleItemRefs,
              let item = store.allItems.first(where: { $0.id == itemID }) else { return }
        updateSingleItemInPlace(item, refs: refs)
    }

    private func rebuildInspector(
        selected: [QueueItem],
        mode: RenderedMode,
        locale: SupportedLocale,
        preserveScroll: Bool
    ) {
        let savedOrigin = preserveScroll ? scrollView.contentView.bounds.origin : nil

        singleItemRefs = nil
        retainedButtonTargets.removeAll(keepingCapacity: true)
        for arranged in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }

        renderedMode = mode
        renderedLocale = locale

        if selected.isEmpty {
            buildEmptyOverview()
        } else if selected.count == 1 {
            buildSingleItemInspector(selected[0])
        } else {
            buildMultiItemInspector(selected)
        }

        view.layoutSubtreeIfNeeded()
        if let savedOrigin {
            let clamped = scrollView.contentView.constrainBoundsRect(
                NSRect(origin: savedOrigin, size: scrollView.contentView.bounds.size)
            ).origin
            scrollView.contentView.scroll(to: clamped)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            let topOrigin = NSPoint(x: 0, y: -scrollView.contentInsets.top)
            scrollView.contentView.scroll(to: topOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: - Empty Selection Overview

    private func buildEmptyOverview() {
        let loc = store.localization

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        contentStack.addArrangedSubview(icon)

        let title = makeLabel(loc.gui("MAC_INSPECTOR_NO_SELECTION"), size: 14, weight: .semibold, color: .secondaryLabelColor)
        let subtitle = makeLabel(loc.gui("MAC_INSPECTOR_NO_SELECTION_HINT"), size: 12, color: .tertiaryLabelColor, wraps: true)

        addFullWidth(title, to: contentStack, horizontalInset: 16)
        addFullWidth(subtitle, to: contentStack, horizontalInset: 16)
        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        let totalBytes = store.allItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let readyKeys = store.allItems.filter { $0.keyState == .present || $0.keyState == .recovered }.count
        let missingKeys = store.allItems.filter { $0.keyState == .missing }.count
        let notEncoded = store.notEncodedItems.count
        let errors = store.failedItems.count

        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_OVERVIEW")), to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_FILES"), "\(store.allItems.count)").row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_CHECKED_FOR_BATCH"), "\(store.checkedItems.count)").row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_TOTAL_SIZE"), CharlotteFormatters.formatSize(totalBytes)).row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_KEYS_READY"), "\(readyKeys)").row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_MISSING_KEYS"), "\(missingKeys)").row, to: contentStack, horizontalInset: 16)
        if notEncoded > 0 {
            addFullWidth(makeKeyValueRow(loc.gui("STATUS_NOT_ENCODED"), "\(notEncoded)", valueColor: CharlotteTheme.warning).row, to: contentStack, horizontalInset: 16)
        }
        if errors > 0 {
            addFullWidth(makeKeyValueRow(loc.gui("STATUS_ERROR"), "\(errors)", valueColor: CharlotteTheme.error).row, to: contentStack, horizontalInset: 16)
        }
    }

    // MARK: - Single Cutscene Inspector

    private func buildSingleItemInspector(_ item: QueueItem) {
        let loc = store.localization
        let itemID = item.id

        // Header: file name + explicit-height status badge + inline progress bar
        let nameLabel = makeLabel(item.fileName, size: 14, weight: .semibold, color: .labelColor, wraps: true, selectable: true)
        addFullWidth(nameLabel, to: contentStack, horizontalInset: 16)

        let statusBadge = InspectorStatusBadgeView()
        contentStack.addArrangedSubview(statusBadge)

        let progressRowPair = makeKeyValueRow(loc.gui("MAC_INSPECTOR_PROGRESS"), "0%", monospaceValue: true)
        let progressBar = NSProgressIndicator()
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0.0
        progressBar.maxValue = 1.0
        progressBar.controlSize = .small

        let progressContainer = NSStackView()
        progressContainer.translatesAutoresizingMaskIntoConstraints = false
        progressContainer.orientation = .vertical
        progressContainer.alignment = .leading
        progressContainer.spacing = 4
        addFullWidth(progressRowPair.row, to: progressContainer, horizontalInset: 0)
        addFullWidth(progressBar, to: progressContainer, horizontalInset: 0)
        addFullWidth(progressContainer, to: contentStack, horizontalInset: 16)

        // Amber NotEncoded banner + one-click Re-encode (Overwrite)
        let notEncodedNote = makeLabel(
            loc.gui("NOT_ENCODED_DETAIL"),
            size: 11.5,
            weight: .medium,
            color: CharlotteTheme.warning,
            wraps: true
        )
        let reencodeButton = makeButton(
            loc.gui("MAC_QUEUE_REENCODE_OVERWRITE"),
            symbol: "arrow.trianglehead.2.clockwise.rotate.90",
            enabled: store.canRunEngine
        ) { [weak self] in
            guard let self, let live = self.liveItem(for: itemID) else { return }
            self.store.reencodeOverwrite(items: [live])
        }
        let notEncodedContainer = NSStackView()
        notEncodedContainer.translatesAutoresizingMaskIntoConstraints = false
        notEncodedContainer.orientation = .vertical
        notEncodedContainer.alignment = .leading
        notEncodedContainer.spacing = 6
        addFullWidth(notEncodedNote, to: notEncodedContainer, horizontalInset: 0)
        notEncodedContainer.addArrangedSubview(reencodeButton)
        addFullWidth(notEncodedContainer, to: contentStack, horizontalInset: 16)

        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        // File Metadata
        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_FILE")), to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_SIZE"), CharlotteFormatters.formatSize(item.sizeBytes)).row, to: contentStack, horizontalInset: 16)
        let versionRow = makeKeyValueRow(loc.gui("MAC_INSPECTOR_VERSION"), "")
        addFullWidth(versionRow.row, to: contentStack, horizontalInset: 16)
        let cipherRow = makeKeyValueRow(loc.gui("MAC_INSPECTOR_CIPHER"), "")
        addFullWidth(cipherRow.row, to: contentStack, horizontalInset: 16)

        let sourcePathRow = makeCompactPathRow(
            path: item.url.path,
            revealTitle: loc.gui("MAC_INSPECTOR_REVEAL_SOURCE"),
            copyTitle: loc.gui("MAC_INSPECTOR_COPY_PATH"),
            revealEnabled: FileManager.default.fileExists(atPath: item.url.path),
            onReveal: { [weak self] in
                guard let self, let live = self.liveItem(for: itemID) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([live.url])
            },
            onCopy: { [weak self] in
                guard let self, let live = self.liveItem(for: itemID) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(live.url.path, forType: .string)
            }
        )
        addFullWidth(sourcePathRow.container, to: contentStack, horizontalInset: 16)

        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        // Decryption Key (Masked by default with inline eye reveal toggle)
        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_KEY")), to: contentStack, horizontalInset: 16)
        let keySourceRow = makeKeyValueRow(loc.gui("MAC_INSPECTOR_KEY_SOURCE"), "")
        addFullWidth(keySourceRow.row, to: contentStack, horizontalInset: 16)

        let keyValueLabel = NSTextField(labelWithString: Self.maskedKeyDisplay)
        keyValueLabel.translatesAutoresizingMaskIntoConstraints = false
        keyValueLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        keyValueLabel.textColor = .secondaryLabelColor
        keyValueLabel.usesSingleLineMode = true
        keyValueLabel.lineBreakMode = .byTruncatingMiddle
        keyValueLabel.cell?.wraps = false
        keyValueLabel.cell?.isScrollable = false
        keyValueLabel.isSelectable = false
        keyValueLabel.setContentHuggingPriority(.init(100), for: .horizontal)
        keyValueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let keyRevealButton = makeIconButton(
            symbol: "eye",
            toolTip: loc.gui("MAC_INSPECTOR_KEY_REVEAL"),
            enabled: true
        ) { [weak self] in
            self?.toggleKeyReveal()
        }

        let keyPillContainer = makePillContainer(leadingView: keyValueLabel, trailingControls: [keyRevealButton])
        addFullWidth(keyPillContainer, to: contentStack, horizontalInset: 16)

        let copyKeyButton = makeButton(loc.gui("COPY_VIDEO_KEY"), symbol: "doc.on.doc", enabled: true) { [weak self] in
            guard let self, let key = self.liveItem(for: itemID)?.videoKey else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(key, forType: .string)
        }
        let recoverKeyButton = makeButton(loc.gui("RECOVER_KEY"), symbol: "key.viewfinder", enabled: store.canRunEngine) { [weak self] in
            guard let self, let live = self.liveItem(for: itemID) else { return }
            self.store.recoverKeys(for: [live])
        }
        let setKeyButton = makeButton(loc.gui("SET_KEY_MANUALLY"), symbol: "key", enabled: store.canRunEngine) { [weak self] in
            guard let self, let live = self.liveItem(for: itemID) else { return }
            self.onRequestManualKey?(live)
        }

        let keyActions = NSStackView(views: [
            copyKeyButton,
            recoverKeyButton,
            setKeyButton,
        ])
        keyActions.translatesAutoresizingMaskIntoConstraints = false
        keyActions.orientation = .vertical
        keyActions.alignment = .leading
        keyActions.spacing = 5
        contentStack.addArrangedSubview(keyActions)

        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        // Subtitles & Assets (global Fonts row omitted unless required fonts are missing)
        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_SUBTITLES_ASSETS")), to: contentStack, horizontalInset: 16)
        let subs = item.subtitles ?? []
        if item.subtitles == nil {
            addFullWidth(makeLabel(loc.gui("MAC_INSPECTOR_SUBTITLES_NOT_PROBED"), size: 11.5, color: .tertiaryLabelColor), to: contentStack, horizontalInset: 16)
        } else if subs.isEmpty {
            addFullWidth(makeLabel(loc.gui("NO_SUBTITLES_TIP"), size: 11.5, color: .tertiaryLabelColor, wraps: true), to: contentStack, horizontalInset: 16)
        } else {
            let defaultCode = store.settings.options.defaultSubtitle.rawValue
            let pillContainer = makeSubtitlePills(codes: subs, highlightCode: defaultCode)
            contentStack.addArrangedSubview(pillContainer)
        }

        let missingFonts = missingRequiredGameFonts()
        if !missingFonts.isEmpty {
            let missingNames = missingFonts.map(\.fileName).joined(separator: ", ")
            addFullWidth(makeKeyValueRow(
                loc.gui("MAC_INSPECTOR_MISSING_GAME_FONTS"),
                missingNames,
                valueColor: CharlotteTheme.warning
            ).row, to: contentStack, horizontalInset: 16)
        }

        let cardInstalled = isNameCardInstalled(for: item)
        var downloadCardsButton: NSButton?
        if item.hasNameCard {
            addFullWidth(makeKeyValueRow(
                loc.gui("MAC_INSPECTOR_NAME_CARD"),
                cardInstalled ? loc.gui("MAC_INSPECTOR_CARD_READY") : loc.gui("MAC_INSPECTOR_CARD_NOT_DOWNLOADED"),
                valueColor: cardInstalled ? CharlotteTheme.success : CharlotteTheme.warning
            ).row, to: contentStack, horizontalInset: 16)
            if !cardInstalled {
                let btn = makeButton(
                    loc.gui("MAC_INSPECTOR_DOWNLOAD_CARD_ASSETS"),
                    symbol: "arrow.down.circle",
                    enabled: !store.isBusy
                ) { [weak self] in
                    self?.onRequestDownloadCards?()
                }
                downloadCardsButton = btn
                contentStack.addArrangedSubview(btn)
            }
        } else {
            addFullWidth(makeKeyValueRow(
                loc.gui("MAC_INSPECTOR_NAME_CARD"),
                loc.gui("MAC_INSPECTOR_CARD_NONE"),
                valueColor: .secondaryLabelColor
            ).row, to: contentStack, horizontalInset: 16)
        }

        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        // Output Preview
        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_OUTPUT")), to: contentStack, horizontalInset: 16)
        let outputStatusRow = makeKeyValueRow(loc.gui("MAC_INSPECTOR_OUTPUT_STATUS"), "")
        addFullWidth(outputStatusRow.row, to: contentStack, horizontalInset: 16)

        let initialOutputPath = displayOutputPath(for: item)
        let outputPathRow = makeCompactPathRow(
            path: initialOutputPath,
            revealTitle: loc.gui("MAC_QUEUE_REVEAL_OUTPUT"),
            copyTitle: loc.gui("MAC_INSPECTOR_COPY_PATH"),
            revealEnabled: FileManager.default.fileExists(atPath: initialOutputPath),
            onReveal: { [weak self] in
                guard let self, let live = self.liveItem(for: itemID) else { return }
                self.onRequestRevealOutput?(live)
            },
            onCopy: { [weak self] in
                guard let self, let live = self.liveItem(for: itemID) else { return }
                let path = self.displayOutputPath(for: live)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        )
        addFullWidth(outputPathRow.container, to: contentStack, horizontalInset: 16)

        // Diagnostics (Error / Skipped)
        let diagnosticsSeparator = makeSeparator()
        let diagnosticsHeader = makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_DIAGNOSTICS"))
        let diagnosticsLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor, wraps: true, selectable: true)
        let retryButton = makeButton(loc.gui("RETRY_FAILED"), symbol: "arrow.clockwise", enabled: store.canRunEngine) { [weak self] in
            guard let self, let live = self.liveItem(for: itemID) else { return }
            self.store.startConversion(items: [live])
        }
        let diagnosticsContainer = NSStackView()
        diagnosticsContainer.translatesAutoresizingMaskIntoConstraints = false
        diagnosticsContainer.orientation = .vertical
        diagnosticsContainer.alignment = .leading
        diagnosticsContainer.spacing = 6
        addFullWidth(diagnosticsHeader, to: diagnosticsContainer, horizontalInset: 0)
        addFullWidth(diagnosticsLabel, to: diagnosticsContainer, horizontalInset: 0)
        diagnosticsContainer.addArrangedSubview(retryButton)

        addFullWidth(diagnosticsSeparator, to: contentStack, horizontalInset: 16)
        addFullWidth(diagnosticsContainer, to: contentStack, horizontalInset: 16)

        let refs = SingleItemRefs(
            itemID: itemID,
            statusBadgeContainer: statusBadge,
            statusBadge: statusBadge,
            progressContainer: progressContainer,
            progressBar: progressBar,
            progressPercentLabel: progressRowPair.valueLabel,
            notEncodedContainer: notEncodedContainer,
            reencodeButton: reencodeButton,
            versionValueLabel: versionRow.valueLabel,
            cipherValueLabel: cipherRow.valueLabel,
            sourceRevealButton: sourcePathRow.revealButton,
            keySourceValueLabel: keySourceRow.valueLabel,
            keyPillContainer: keyPillContainer,
            keyValueLabel: keyValueLabel,
            keyRevealButton: keyRevealButton,
            copyKeyRow: copyKeyButton,
            copyKeyButton: copyKeyButton,
            recoverKeyRow: recoverKeyButton,
            recoverKeyButton: recoverKeyButton,
            setKeyButton: setKeyButton,
            downloadCardsButton: downloadCardsButton,
            outputPathLabel: outputPathRow.pathLabel,
            outputRevealButton: outputPathRow.revealButton,
            outputStatusValueLabel: outputStatusRow.valueLabel,
            diagnosticsSeparator: diagnosticsSeparator,
            diagnosticsContainer: diagnosticsContainer,
            diagnosticsLabel: diagnosticsLabel,
            retryRow: retryButton,
            retryButton: retryButton,
            renderedSubtitles: item.subtitles,
            renderedDefaultSubtitle: store.settings.options.defaultSubtitle,
            renderedMissingFonts: missingFonts,
            renderedHasNameCard: item.hasNameCard,
            renderedCardInstalled: cardInstalled
        )
        singleItemRefs = refs
        updateSingleItemInPlace(item, refs: refs)
    }

    private func updateSingleItemInPlace(_ item: QueueItem, refs: SingleItemRefs) {
        let loc = store.localization

        // Status badge
        let showStatus = (item.status != .pending)
        refs.statusBadgeContainer.isHidden = !showStatus
        refs.statusBadge.configure(status: item.status, stage: item.stage, detail: item.detail, localization: loc)

        // Progress bar + tabular percent
        refs.progressContainer.isHidden = !item.hasProgress
        if item.hasProgress {
            let clamped = min(max(item.progress, 0.0), 1.0)
            refs.progressBar.doubleValue = clamped
            refs.progressPercentLabel.stringValue = "\(Int((clamped * 100.0).rounded()))%"
        }

        // Amber NotEncoded callout + Re-encode button
        refs.notEncodedContainer.isHidden = (item.status != .notEncoded)
        refs.reencodeButton.isEnabled = store.canRunEngine

        // File metadata
        refs.versionValueLabel.stringValue = item.version ?? (item.isProbed ? "?" : loc.gui("MAC_INSPECTOR_NOT_PROBED"))
        refs.cipherValueLabel.stringValue = item.streamCipher
            ? loc.gui("MAC_INSPECTOR_CIPHER_AES")
            : loc.gui("MAC_INSPECTOR_CIPHER_XOR")
        refs.sourceRevealButton.isEnabled = FileManager.default.fileExists(atPath: item.url.path)

        // Decryption key source + masked/revealed pill + actions
        switch item.keyState {
        case .unknown:
            refs.keySourceValueLabel.stringValue = loc.gui("MAC_INSPECTOR_NOT_PROBED")
        case .present:
            refs.keySourceValueLabel.stringValue = "keys.json"
        case .missing:
            refs.keySourceValueLabel.stringValue = loc.gui("MAC_INSPECTOR_KEY_MISSING")
        case .recovered:
            refs.keySourceValueLabel.stringValue = loc.gui("KEY_RECOVERED")
        }

        if let key = item.videoKey, !key.isEmpty {
            refs.keyPillContainer.isHidden = false
            updateKeyPillPresentation(key: key, refs: refs)
            refs.copyKeyRow.isHidden = false
            refs.copyKeyButton.isEnabled = true
        } else {
            refs.keyPillContainer.isHidden = true
            refs.copyKeyRow.isHidden = true
        }

        let showRecover = !item.streamCipher && item.keyState == .missing
        refs.recoverKeyRow.isHidden = !showRecover
        refs.recoverKeyButton.isEnabled = store.canRunEngine
        refs.setKeyButton.isEnabled = store.canRunEngine

        // Card asset download button enabled state
        refs.downloadCardsButton?.isEnabled = !store.isBusy

        // Output path + status
        let outputPath = displayOutputPath(for: item)
        let existsOnDisk = FileManager.default.fileExists(atPath: outputPath)
        refs.outputPathLabel.stringValue = outputPath
        refs.outputPathLabel.toolTip = outputPath
        refs.outputRevealButton.isEnabled = existsOnDisk
        refs.outputStatusValueLabel.stringValue = existsOnDisk
            ? (store.settings.options.skipExisting
                ? loc.gui("MAC_INSPECTOR_OUTPUT_EXISTS_SKIP")
                : loc.gui("MAC_INSPECTOR_OUTPUT_EXISTS_OVERWRITE"))
            : loc.gui("MAC_INSPECTOR_OUTPUT_READY_TO_WRITE")

        // Diagnostics (Error / Skipped)
        let showDiagnostics = (item.status == .error || item.status == .skipped) && !(item.detail ?? "").isEmpty
        refs.diagnosticsSeparator.isHidden = !showDiagnostics
        refs.diagnosticsContainer.isHidden = !showDiagnostics
        if showDiagnostics {
            refs.diagnosticsLabel.stringValue = item.detail ?? ""
            refs.diagnosticsLabel.textColor = (item.status == .error) ? CharlotteTheme.error : .secondaryLabelColor
            refs.retryRow.isHidden = (item.status != .error)
            refs.retryButton.isEnabled = store.canRunEngine
        }
    }

    private func toggleKeyReveal() {
        guard let refs = singleItemRefs,
              let key = liveItem(for: refs.itemID)?.videoKey,
              !key.isEmpty else { return }
        isKeyRevealed.toggle()
        updateKeyPillPresentation(key: key, refs: refs)
    }

    private func updateKeyPillPresentation(key: String, refs: SingleItemRefs) {
        let loc = store.localization
        if isKeyRevealed {
            refs.keyValueLabel.stringValue = key
            refs.keyValueLabel.textColor = .labelColor
            refs.keyValueLabel.isSelectable = true
            refs.keyValueLabel.toolTip = key
            let hideLabel = loc.gui("MAC_INSPECTOR_KEY_HIDE")
            refs.keyRevealButton.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: hideLabel)
            refs.keyRevealButton.toolTip = hideLabel
            refs.keyRevealButton.setAccessibilityLabel(hideLabel)
        } else {
            refs.keyValueLabel.stringValue = Self.maskedKeyDisplay
            refs.keyValueLabel.textColor = .secondaryLabelColor
            refs.keyValueLabel.isSelectable = false
            refs.keyValueLabel.toolTip = nil
            let revealLabel = loc.gui("MAC_INSPECTOR_KEY_REVEAL")
            refs.keyRevealButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: revealLabel)
            refs.keyRevealButton.toolTip = revealLabel
            refs.keyRevealButton.setAccessibilityLabel(revealLabel)
        }
    }

    // MARK: - Multi-Selection Inspector

    private func buildMultiItemInspector(_ items: [QueueItem]) {
        let loc = store.localization
        let totalSize = items.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let checkedCount = items.filter(\.isChecked).count
        let streamCount = items.filter(\.streamCipher).count
        let missingKeys = items.filter { $0.keyState == .missing }.count
        let notEncoded = items.filter { $0.status == .notEncoded }

        addFullWidth(makeLabel(
            loc.gui("MAC_INSPECTOR_MULTI_SELECTED", values: ["count": String(items.count)]),
            size: 14,
            weight: .semibold
        ), to: contentStack, horizontalInset: 16)
        addFullWidth(makeLabel(CharlotteFormatters.formatSize(totalSize), size: 12, color: .secondaryLabelColor), to: contentStack, horizontalInset: 16)
        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        addFullWidth(makeSectionHeader(loc.gui("MAC_INSPECTOR_SECTION_BREAKDOWN")), to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_CHECKED_FOR_BATCH"), "\(checkedCount) / \(items.count)").row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_CIPHER_BREAKDOWN"), "\(items.count - streamCount) / \(streamCount)").row, to: contentStack, horizontalInset: 16)
        addFullWidth(makeKeyValueRow(loc.gui("MAC_INSPECTOR_MISSING_KEYS"), "\(missingKeys)").row, to: contentStack, horizontalInset: 16)
        if !notEncoded.isEmpty {
            addFullWidth(makeKeyValueRow(loc.gui("STATUS_NOT_ENCODED"), "\(notEncoded.count)", valueColor: CharlotteTheme.warning).row, to: contentStack, horizontalInset: 16)
        }

        addFullWidth(makeSeparator(), to: contentStack, horizontalInset: 16)

        let startBtn = makeButton(
            loc.gui("MAC_INSPECTOR_START_SELECTED", values: ["count": String(items.count)]),
            symbol: "play.fill",
            enabled: store.canRunEngine
        ) { [weak self] in
            self?.store.startConversion(items: items)
        }
        contentStack.addArrangedSubview(startBtn)

        if !notEncoded.isEmpty {
            let reencodeBtn = makeButton(
                loc.gui("MAC_INSPECTOR_REENCODE_NOT_ENCODED_COUNT", values: ["count": String(notEncoded.count)]),
                symbol: "arrow.trianglehead.2.clockwise.rotate.90",
                enabled: store.canRunEngine
            ) { [weak self] in
                self?.store.reencodeOverwrite(items: notEncoded)
            }
            contentStack.addArrangedSubview(reencodeBtn)
        }

        let toggleBatchBtn = makeButton(
            checkedCount < items.count
                ? loc.gui("MAC_INSPECTOR_CHECK_SELECTED")
                : loc.gui("MAC_INSPECTOR_UNCHECK_SELECTED"),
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

    // MARK: - Domain Helpers

    private func liveItem(for id: UUID) -> QueueItem? {
        store.allItems.first(where: { $0.id == id })
    }

    private func missingRequiredGameFonts() -> [GameFontKind] {
        let cachedFonts = store.fontManager.validatedCachedFonts()
        return GameFontKind.allCases.filter { cachedFonts[$0] == nil }
    }

    private func isNameCardInstalled(for item: QueueItem) -> Bool {
        guard item.hasNameCard else { return false }
        return FileManager.default.fileExists(
            atPath: store.paths.cardsDataDirectory
                .appendingPathComponent("\(SubtitleSyncManager.stripGenderSuffix(item.stem)).json")
                .path
        )
    }

    private func displayOutputPath(for item: QueueItem) -> String {
        if let outputPath = item.outputPath {
            return outputPath
        }
        return item.predictedOutputURL(
            outputDirectory: store.resolvedOutputDirectoryURL,
            flatOutput: store.settings.options.flatOutput
        ).path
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
                let pill = InspectorPillView(
                    fillColor: isDefault
                        ? CharlotteTheme.pillBackground(for: CharlotteTheme.accent)
                        : NSColor.quaternaryLabelColor,
                    cornerRadius: 6
                )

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

    private func addFullWidth(_ child: NSView, to stack: NSStackView, horizontalInset: CGFloat) {
        child.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: horizontalInset),
            child.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -horizontalInset),
        ])
    }

    private func makeCompactPathRow(
        path: String,
        revealTitle: String,
        copyTitle: String,
        revealEnabled: Bool,
        onReveal: @escaping @MainActor () -> Void,
        onCopy: @escaping @MainActor () -> Void
    ) -> (container: NSView, pathLabel: NSTextField, revealButton: NSButton) {
        let pathLabel = NSTextField(labelWithString: path)
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.usesSingleLineMode = true
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.cell?.wraps = false
        pathLabel.cell?.isScrollable = false
        pathLabel.toolTip = path
        pathLabel.setContentHuggingPriority(.init(100), for: .horizontal)
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let revealButton = makeIconButton(symbol: "folder", toolTip: revealTitle, enabled: revealEnabled, action: onReveal)
        let copyButton = makeIconButton(symbol: "doc.on.doc", toolTip: copyTitle, enabled: true, action: onCopy)

        let container = makePillContainer(leadingView: pathLabel, trailingControls: [revealButton, copyButton])
        return (container, pathLabel, revealButton)
    }

    private func makePillContainer(leadingView: NSView, trailingControls: [NSView]) -> NSView {
        let pill = InspectorPillView(
            fillColor: .quaternaryLabelColor,
            cornerRadius: 6
        )
        pill.translatesAutoresizingMaskIntoConstraints = false

        var views: [NSView] = [leadingView]
        views.append(contentsOf: trailingControls)

        let stack = NSStackView(views: views)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 4

        pill.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),
            pill.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
        return pill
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

    private func makeKeyValueRow(
        _ key: String,
        _ value: String,
        valueColor: NSColor = .labelColor,
        monospaceValue: Bool = false
    ) -> (row: NSView, valueLabel: NSTextField) {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.distribution = .fill
        row.spacing = 8

        let kLabel = makeLabel(key, size: 11.5, color: .secondaryLabelColor)
        kLabel.setContentHuggingPriority(.required, for: .horizontal)
        kLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let vLabel = makeLabel(value, size: 11.5, weight: .medium, color: valueColor, monospace: monospaceValue, wraps: true, selectable: true)
        vLabel.alignment = .right
        vLabel.setContentHuggingPriority(.init(100), for: .horizontal)
        vLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(kLabel)
        row.addArrangedSubview(vLabel)
        return (row, vLabel)
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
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

    private func makeIconButton(
        symbol: String,
        toolTip: String,
        enabled: Bool,
        action: @escaping @MainActor () -> Void
    ) -> NSButton {
        let target = MenuClosureTarget(handler: action)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip) ?? NSImage()
        let btn = NSButton(image: image, target: target, action: #selector(MenuClosureTarget.invoke))
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.bezelStyle = .accessoryBarAction
        btn.isBordered = false
        btn.controlSize = .small
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        btn.contentTintColor = .secondaryLabelColor
        btn.toolTip = toolTip
        btn.setAccessibilityLabel(toolTip)
        btn.isEnabled = enabled
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 20),
            btn.heightAnchor.constraint(equalToConstant: 20),
        ])
        retainedButtonTargets.append(target)
        return btn
    }
}

/// Appearance-reactive rounded pill background view so tints adapt live across Light/Dark Aqua.
@MainActor
private final class InspectorPillView: NSView {
    var fillColor: NSColor {
        didSet { needsDisplay = true }
    }

    init(fillColor: NSColor = .clear, cornerRadius: CGFloat = 6) {
        self.fillColor = fillColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
        }
    }
}

/// Self-sizing inline status badge for `InspectorViewController` with explicit top and bottom
/// constraints so it never collapses to `height == 0` inside an `NSStackView`.
@MainActor
private final class InspectorStatusBadgeView: NSView {
    private let pillView: InspectorPillView = {
        let view = InspectorPillView(fillColor: .clear, cornerRadius: 9)
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private let pulseDot: InspectorPillView = {
        let view = InspectorPillView(fillColor: .clear, cornerRadius: 3)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = true
        return view
    }()

    private let iconView: NSImageView = {
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        iv.isHidden = true
        return iv
    }()

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .systemFont(ofSize: 11.5, weight: .medium)
        tf.lineBreakMode = .byTruncatingTail
        return tf
    }()

    private var isPulsing = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [pulseDot, iconView, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        pillView.addSubview(stack)
        addSubview(pillView)

        NSLayoutConstraint.activate([
            pulseDot.widthAnchor.constraint(equalToConstant: 6),
            pulseDot.heightAnchor.constraint(equalToConstant: 6),
            stack.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: pillView.topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: pillView.bottomAnchor, constant: -3),
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillView.topAnchor.constraint(equalTo: topAnchor),
            pillView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopPulse()
        }
    }

    func configure(
        status: JobStatus,
        stage: String?,
        detail: String?,
        localization: LocalizationStore
    ) {
        toolTip = detail
        switch status {
        case .pending:
            pillView.isHidden = true
            stopPulse()

        case .queued:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = true
            label.stringValue = localization.gui("STATUS_QUEUED")
            label.textColor = .secondaryLabelColor
            pillView.fillColor = .quaternaryLabelColor

        case .running:
            pillView.isHidden = false
            iconView.isHidden = true
            pulseDot.isHidden = false
            pulseDot.fillColor = CharlotteTheme.accent
            label.stringValue = StatusCellView.localizedStage(stage, localization: localization)
            label.textColor = CharlotteTheme.accent
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.accent)
            startPulseIfAllowed()

        case .done:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.success
            label.stringValue = localization.gui("STATUS_DONE")
            label.textColor = CharlotteTheme.success
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.success)

        case .notEncoded:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.warning
            label.stringValue = localization.gui("STATUS_NOT_ENCODED")
            label.textColor = CharlotteTheme.warning
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.warning)

        case .skipped:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = true
            label.stringValue = localization.gui("STATUS_SKIPPED")
            label.textColor = .secondaryLabelColor
            pillView.fillColor = .quaternaryLabelColor

        case .error:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.error
            label.stringValue = localization.gui("STATUS_ERROR")
            label.textColor = CharlotteTheme.error
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.error)

        case .cancelled:
            pillView.isHidden = false
            stopPulse()
            pulseDot.isHidden = true
            iconView.isHidden = true
            label.stringValue = localization.gui("STATUS_CANCELLED")
            label.textColor = CharlotteTheme.warning
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.warning)
        }
    }

    private func startPulseIfAllowed() {
        guard !isPulsing, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        isPulsing = true
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.25
        anim.duration = 0.7
        anim.autoreverses = true
        anim.repeatCount = .infinity
        pulseDot.layer?.add(anim, forKey: "charlotte.inspector.pulse")
    }

    private func stopPulse() {
        guard isPulsing else { return }
        isPulsing = false
        pulseDot.layer?.removeAnimation(forKey: "charlotte.inspector.pulse")
    }
}

private final class FlippedInspectorView: NSView {
    override var isFlipped: Bool { true }
}
