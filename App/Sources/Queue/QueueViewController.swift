// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// High-performance Pure AppKit `NSTableView` cutscene queue controller:
/// - Fixed 36pt rows (`usesAutomaticRowHeights = false`) for 120Hz scrolling across 1,000+ rows
/// - O(1) in-place progress bar & status updates without `reloadData()`
/// - 33ms coalesced probe metadata row updates
/// - Strictly decoupled Inspector row selection (`selectedRowIndexes`) vs Column 0 batch checkmarks (`isChecked`)
@MainActor
public final class QueueViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private enum ColumnID {
        static let check = NSUserInterfaceItemIdentifier("check")
        static let name = NSUserInterfaceItemIdentifier("name")
        static let size = NSUserInterfaceItemIdentifier("size")
        static let version = NSUserInterfaceItemIdentifier("version")
        static let key = NSUserInterfaceItemIdentifier("key")
        static let subtitles = NSUserInterfaceItemIdentifier("subtitles")
        static let status = NSUserInterfaceItemIdentifier("status")
        static let progress = NSUserInterfaceItemIdentifier("progress")
    }

    public let store: MainStore

    /// Callbacks to `MainWindowController` for presenting sheets / Finder actions / empty-state imports.
    public var onRequestManualKey: ((_ item: QueueItem) -> Void)?
    public var onRequestRevealOutput: ((_ item: QueueItem) -> Void)?
    public var onRequestOpenOutputFolder: (() -> Void)?
    public var onRequestOpenFolder: (() -> Void)?
    public var onRequestAddFiles: (() -> Void)?
    public var onRequestLoadFromGame: ((_ anchorView: NSView) -> Void)?

    private let scrollView = NSScrollView()
    public let tableView = QueueTableView()
    private let checkHeaderCell = TriStateCheckHeaderCell()

    // Full-canvas empty-queue state (hides orphan table headers & gridlines when queue has 0 items).
    private let emptyQueueContainer = NSBox()
    private let emptyIconBadge = NSBox()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptyHintLabel = NSTextField(wrappingLabelWithString: "")
    internal let emptyLoadFromGameButton = NSButton(title: "", target: nil, action: nil)
    internal let emptyOpenFolderButton = NSButton(title: "", target: nil, action: nil)
    internal let emptyAddFilesButton = NSButton(title: "", target: nil, action: nil)
    private var emptyPrimaryWidthConstraint: NSLayoutConstraint?

    // Centered empty-filter state (shown over gridless table when queue is non-empty but filter yields 0 matches).
    private let emptyFilterStack = NSStackView()
    private let emptyFilterTitleLabel = NSTextField(labelWithString: "")
    private let emptyFilterHintLabel = NSTextField(wrappingLabelWithString: "")
    internal let emptyClearFilterButton = NSButton(title: "", target: nil, action: nil)

    internal var isTableHiddenForEmptyQueue: Bool { scrollView.isHidden }
    internal var isEmptyQueueStateVisible: Bool { !emptyQueueContainer.isHidden }
    internal var isEmptyFilterStateVisible: Bool { !emptyFilterStack.isHidden }

    private var visibleRowByID: [UUID: Int] = [:]
    private var pendingProbeIDs = Set<UUID>()
    private var probeFlushTask: Task<Void, Never>?
    private var isSyncingSelection = false
    private var lastTableContainerWidth: CGFloat = 0
    private var observerIDs: [UUID] = []

    private var checkColumnIndex = 0
    private var statusColumnIndex = 6
    private var progressColumnIndex = 7
    private var metadataColumnIndexes = IndexSet([2, 3, 4, 5])

    public init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        probeFlushTask?.cancel()
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        configureTableView()
        configureEmptyState()
        bindStore()
        reapplyLocalization()
        reloadFullTablePreservingSelection()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        let containerWidth = scrollView.contentView.bounds.width
        if containerWidth > 0, abs(containerWidth - lastTableContainerWidth) > 0.5 {
            lastTableContainerWidth = containerWidth
            tableView.sizeToFit()
        }
    }

    public func cleanupObservers() {
        probeFlushTask?.cancel()
        probeFlushTask = nil
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    // MARK: - Setup

    private func configureTableView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.style = .fullWidth
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = 36
        tableView.intercellSpacing = NSSize(width: 6, height: 0)
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.gridStyleMask = [.solidHorizontalGridLineMask]
        tableView.dataSource = self
        tableView.delegate = self

        tableView.contextMenuProvider = { [weak self] clickedRow in
            self?.buildContextMenu(forClickedRow: clickedRow)
        }
        tableView.onSpaceToggleChecked = { [weak self] in
            self?.toggleCheckedForSelectedRows()
        }
        tableView.onDeleteSelection = { [weak self] in
            self?.removeSelectedRows()
        }

        // Total minWidths (570pt) + 8 * 6pt intercellSpacing (48pt) = 618pt <= 640pt workspace minThickness,
        // so Progress % never clips off the right edge when the Inspector is open (even with non-overlay scrollers).
        let columns: [(NSUserInterfaceItemIdentifier, CGFloat, CGFloat, CGFloat?, Bool, QueueSortKey?)] = [
            (ColumnID.check, 28, 28, 28, false, nil),
            (ColumnID.name, 230, 114, nil, true, .name),
            (ColumnID.size, 70, 62, 88, true, .size),
            (ColumnID.version, 56, 48, 68, true, .version),
            (ColumnID.key, 92, 72, 126, true, .key),
            (ColumnID.subtitles, 60, 50, 76, true, .subtitles),
            (ColumnID.status, 114, 86, 156, true, .status),
            (ColumnID.progress, 140, 110, 190, true, .progress),
        ]

        for (colID, width, minW, maxW, flexible, sortKey) in columns {
            let col = NSTableColumn(identifier: colID)
            col.width = width
            col.minWidth = minW
            if let maxW { col.maxWidth = maxW }
            col.resizingMask = flexible ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            if colID == ColumnID.check {
                col.headerCell = checkHeaderCell
                col.resizingMask = []
            } else if let sortKey {
                if colID == ColumnID.size {
                    col.headerCell.alignment = .right
                }
                col.sortDescriptorPrototype = NSSortDescriptor(key: sortKey.rawValue, ascending: true)
            }
            tableView.addTableColumn(col)
        }

        checkColumnIndex = tableView.column(withIdentifier: ColumnID.check)
        statusColumnIndex = tableView.column(withIdentifier: ColumnID.status)
        progressColumnIndex = tableView.column(withIdentifier: ColumnID.progress)
        metadataColumnIndexes = IndexSet([
            tableView.column(withIdentifier: ColumnID.size),
            tableView.column(withIdentifier: ColumnID.version),
            tableView.column(withIdentifier: ColumnID.key),
            tableView.column(withIdentifier: ColumnID.subtitles),
        ].filter { $0 >= 0 })

        scrollView.documentView = tableView
        view.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureEmptyState() {
        // 1. Full-canvas empty-queue state (shown when store.allItems.isEmpty).
        emptyQueueContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyQueueContainer.boxType = .custom
        emptyQueueContainer.borderType = .noBorder
        emptyQueueContainer.borderWidth = 0
        emptyQueueContainer.fillColor = .textBackgroundColor
        emptyQueueContainer.contentViewMargins = .zero

        emptyIconBadge.translatesAutoresizingMaskIntoConstraints = false
        emptyIconBadge.boxType = .custom
        emptyIconBadge.borderType = .noBorder
        emptyIconBadge.borderWidth = 0
        emptyIconBadge.cornerRadius = 14
        emptyIconBadge.fillColor = .quaternaryLabelColor
        emptyIconBadge.contentViewMargins = .zero

        let symbol = NSImageView()
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.image = NSImage(systemSymbolName: "film.stack", accessibilityDescription: nil)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .medium)
        symbol.contentTintColor = .secondaryLabelColor
        emptyIconBadge.contentView?.addSubview(symbol)
        if let badgeContent = emptyIconBadge.contentView {
            NSLayoutConstraint.activate([
                symbol.centerXAnchor.constraint(equalTo: badgeContent.centerXAnchor),
                symbol.centerYAnchor.constraint(equalTo: badgeContent.centerYAnchor),
            ])
        }

        emptyTitleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        emptyTitleLabel.textColor = .labelColor
        emptyTitleLabel.alignment = .center

        emptyHintLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyHintLabel.textColor = .secondaryLabelColor
        emptyHintLabel.alignment = .center
        emptyHintLabel.preferredMaxLayoutWidth = 380

        for btn in [emptyLoadFromGameButton, emptyOpenFolderButton, emptyAddFilesButton] {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.bezelStyle = .push
            btn.borderShape = .capsule
            btn.controlSize = .large
            btn.imagePosition = .imageLeading
            btn.imageHugsTitle = true
            btn.target = self
        }
        emptyLoadFromGameButton.action = #selector(emptyLoadFromGamePressed(_:))
        emptyOpenFolderButton.action = #selector(emptyOpenFolderPressed(_:))
        emptyAddFilesButton.action = #selector(emptyAddFilesPressed(_:))

        let secondaryRow = NSStackView(views: [
            emptyOpenFolderButton,
            emptyAddFilesButton,
        ])
        secondaryRow.translatesAutoresizingMaskIntoConstraints = false
        secondaryRow.orientation = .horizontal
        secondaryRow.alignment = .centerY
        secondaryRow.spacing = 10

        let actionsStack = NSStackView(views: [
            emptyLoadFromGameButton,
            secondaryRow,
        ])
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        actionsStack.orientation = .vertical
        actionsStack.alignment = .centerX
        actionsStack.spacing = 10
        actionsStack.detachesHiddenViews = true

        let emptyStack = NSStackView(views: [
            emptyIconBadge,
            emptyTitleLabel,
            emptyHintLabel,
            actionsStack,
        ])
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        emptyStack.setCustomSpacing(16, after: emptyIconBadge)
        emptyStack.setCustomSpacing(24, after: emptyHintLabel)

        emptyQueueContainer.contentView?.addSubview(emptyStack)
        view.addSubview(emptyQueueContainer)

        emptyPrimaryWidthConstraint = emptyLoadFromGameButton.widthAnchor.constraint(equalTo: secondaryRow.widthAnchor)

        if let containerContent = emptyQueueContainer.contentView {
            NSLayoutConstraint.activate([
                emptyIconBadge.widthAnchor.constraint(equalToConstant: 56),
                emptyIconBadge.heightAnchor.constraint(equalToConstant: 56),
                emptyOpenFolderButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 128),
                emptyAddFilesButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 128),
                emptyOpenFolderButton.widthAnchor.constraint(equalTo: emptyAddFilesButton.widthAnchor),
                emptyStack.centerXAnchor.constraint(equalTo: containerContent.centerXAnchor),
                emptyStack.centerYAnchor.constraint(equalTo: containerContent.centerYAnchor, constant: -6),
                emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: containerContent.leadingAnchor, constant: 24),
                emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: containerContent.trailingAnchor, constant: -24),
            ])
        }

        NSLayoutConstraint.activate([
            emptyQueueContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            emptyQueueContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyQueueContainer.topAnchor.constraint(equalTo: view.topAnchor),
            emptyQueueContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // 2. Centered empty-filter state (shown when queue has items, but active search/filter hides all).
        let searchSymbol = NSImageView()
        searchSymbol.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchSymbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .light)
        searchSymbol.contentTintColor = .tertiaryLabelColor

        emptyFilterTitleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        emptyFilterTitleLabel.textColor = .secondaryLabelColor
        emptyFilterTitleLabel.alignment = .center

        emptyFilterHintLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyFilterHintLabel.textColor = .tertiaryLabelColor
        emptyFilterHintLabel.alignment = .center
        emptyFilterHintLabel.preferredMaxLayoutWidth = 360

        emptyClearFilterButton.translatesAutoresizingMaskIntoConstraints = false
        emptyClearFilterButton.bezelStyle = .push
        emptyClearFilterButton.borderShape = .capsule
        emptyClearFilterButton.controlSize = .large
        emptyClearFilterButton.font = .systemFont(ofSize: 13, weight: .regular)
        emptyClearFilterButton.tintProminence = .none
        emptyClearFilterButton.target = self
        emptyClearFilterButton.action = #selector(emptyClearFilterPressed(_:))

        emptyFilterStack.translatesAutoresizingMaskIntoConstraints = false
        emptyFilterStack.orientation = .vertical
        emptyFilterStack.alignment = .centerX
        emptyFilterStack.spacing = 6
        emptyFilterStack.addArrangedSubview(searchSymbol)
        emptyFilterStack.addArrangedSubview(emptyFilterTitleLabel)
        emptyFilterStack.addArrangedSubview(emptyFilterHintLabel)
        emptyFilterStack.addArrangedSubview(emptyClearFilterButton)
        emptyFilterStack.setCustomSpacing(12, after: searchSymbol)
        emptyFilterStack.setCustomSpacing(16, after: emptyFilterHintLabel)
        emptyFilterStack.isHidden = true
        view.addSubview(emptyFilterStack)

        NSLayoutConstraint.activate([
            emptyClearFilterButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
            emptyFilterStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyFilterStack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: 12),
            emptyFilterStack.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    private func bindStore() {
        observerIDs.append(store.observeQueue { [weak self] in
            self?.reloadFullTablePreservingSelection()
        })

        observerIDs.append(store.observeProgress { [weak self] itemID, fraction, status, stage in
            self?.applyInPlaceProgressUpdate(itemID: itemID, fraction: fraction, status: status, stage: stage)
        })

        observerIDs.append(store.observeProbeRows { [weak self] ids in
            self?.enqueueProbeCoalescedUpdate(ids: ids)
        })

        observerIDs.append(store.observeGameDiscovery { [weak self] in
            self?.syncEmptyStateActions()
        })

        observerIDs.append(store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
            self?.reloadFullTablePreservingSelection()
        })

        observerIDs.append(store.observeRunState { [weak self] in
            self?.refreshCheckboxEnabledStates()
            self?.syncEmptyStateActions()
        })
    }

    // MARK: - Localization

    public func reapplyLocalization() {
        let loc = store.localization
        setColumnTitle(ColumnID.name, loc.gui("COLUMN_NAME"))
        setColumnTitle(ColumnID.size, loc.gui("COLUMN_SIZE"))
        setColumnTitle(ColumnID.version, loc.gui("COLUMN_VERSION"))
        setColumnTitle(ColumnID.key, loc.gui("COLUMN_KEY"))
        setColumnTitle(ColumnID.subtitles, loc.gui("COLUMN_SUBTITLES"))
        setColumnTitle(ColumnID.status, loc.gui("COLUMN_STATUS"))
        setColumnTitle(ColumnID.progress, loc.gui("COLUMN_PROGRESS"))

        emptyTitleLabel.stringValue = loc.gui("EMPTY_QUEUE_TITLE")
        let hintParagraph = NSMutableParagraphStyle()
        hintParagraph.alignment = .center
        hintParagraph.lineSpacing = 3
        emptyHintLabel.attributedStringValue = NSAttributedString(
            string: loc.gui("EMPTY_QUEUE_HINT"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: hintParagraph,
            ]
        )

        emptyLoadFromGameButton.title = loc.gui("LOAD_FROM_GAME")
        emptyLoadFromGameButton.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: nil)
        emptyOpenFolderButton.title = loc.gui("OPEN_FOLDER")
        emptyOpenFolderButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        emptyAddFilesButton.title = loc.gui("ADD_FILES")
        emptyAddFilesButton.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: nil)

        emptyFilterTitleLabel.stringValue = loc.gui("MAC_QUEUE_NO_MATCHES_TITLE")
        emptyFilterHintLabel.stringValue = loc.gui("MAC_QUEUE_NO_MATCHES_HINT")
        emptyClearFilterButton.title = loc.gui("CLEAR")

        syncEmptyStateActions()
        tableView.headerView?.needsDisplay = true
    }

    private func syncEmptyStateActions() {
        let hasGameInstalls = !store.discoveredGameInstalls.isEmpty
        let canImport = store.canRunEngine

        // Deactivate width match before detaching hidden primary CTA from actionsStack;
        // activate only after re-attaching so Auto Layout always has a common ancestor.
        if !hasGameInstalls {
            emptyPrimaryWidthConstraint?.isActive = false
        }
        emptyLoadFromGameButton.isHidden = !hasGameInstalls
        if hasGameInstalls {
            emptyPrimaryWidthConstraint?.isActive = true
        }

        emptyLoadFromGameButton.isEnabled = canImport
        emptyOpenFolderButton.isEnabled = canImport
        emptyAddFilesButton.isEnabled = canImport

        let primaryFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let secondaryFont = NSFont.systemFont(ofSize: 13, weight: .regular)
        let primarySymbol = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let secondarySymbol = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)

        if hasGameInstalls {
            emptyLoadFromGameButton.tintProminence = .primary
            emptyLoadFromGameButton.font = primaryFont
            emptyLoadFromGameButton.symbolConfiguration = primarySymbol

            emptyOpenFolderButton.tintProminence = .none
            emptyOpenFolderButton.font = secondaryFont
            emptyOpenFolderButton.symbolConfiguration = secondarySymbol

            emptyAddFilesButton.tintProminence = .none
            emptyAddFilesButton.font = secondaryFont
            emptyAddFilesButton.symbolConfiguration = secondarySymbol
        } else {
            emptyLoadFromGameButton.tintProminence = .none
            emptyLoadFromGameButton.font = secondaryFont
            emptyLoadFromGameButton.symbolConfiguration = secondarySymbol

            emptyOpenFolderButton.tintProminence = .primary
            emptyOpenFolderButton.font = primaryFont
            emptyOpenFolderButton.symbolConfiguration = primarySymbol

            emptyAddFilesButton.tintProminence = .none
            emptyAddFilesButton.font = secondaryFont
            emptyAddFilesButton.symbolConfiguration = secondarySymbol
        }
    }

    @objc private func emptyLoadFromGamePressed(_ sender: NSButton) {
        onRequestLoadFromGame?(sender)
    }

    @objc private func emptyOpenFolderPressed(_ sender: Any?) {
        onRequestOpenFolder?()
    }

    @objc private func emptyAddFilesPressed(_ sender: Any?) {
        onRequestAddFiles?()
    }

    @objc private func emptyClearFilterPressed(_ sender: Any?) {
        store.clearFilter()
    }

    private func setColumnTitle(_ id: NSUserInterfaceItemIdentifier, _ title: String) {
        let idx = tableView.column(withIdentifier: id)
        if idx >= 0 {
            tableView.tableColumns[idx].title = title
        }
    }

    // MARK: - Fast In-Place & Coalesced Table Updates

    private func rebuildVisibleRowIndexMap() {
        visibleRowByID.removeAll(keepingCapacity: true)
        for (index, item) in store.visibleItems.enumerated() {
            visibleRowByID[item.id] = index
        }
    }

    private func reloadFullTablePreservingSelection() {
        rebuildVisibleRowIndexMap()
        checkHeaderCell.checkState = store.visibleCheckedHeaderState

        let isQueueEmpty = store.allItems.isEmpty
        let isFilterEmpty = !isQueueEmpty && store.visibleItems.isEmpty
        scrollView.isHidden = isQueueEmpty
        emptyQueueContainer.isHidden = !isQueueEmpty
        emptyFilterStack.isHidden = !isFilterEmpty
        syncEmptyStateActions()

        isSyncingSelection = true
        tableView.reloadData()
        var targetIndexes = IndexSet()
        for id in store.selectedItemIDs {
            if let row = visibleRowByID[id] {
                targetIndexes.insert(row)
            }
        }
        tableView.selectRowIndexes(targetIndexes, byExtendingSelection: false)
        isSyncingSelection = false
        tableView.headerView?.needsDisplay = true
    }

    /// O(1) in-place update on `ProgressCellView` & `StatusCellView` — ZERO `reloadData()`!
    private func applyInPlaceProgressUpdate(
        itemID: UUID,
        fraction: Double,
        status: JobStatus,
        stage: String?
    ) {
        guard let row = visibleRowByID[itemID],
              row < store.visibleItems.count else { return }
        let item = store.visibleItems[row]

        if let progressCell = tableView.view(atColumn: progressColumnIndex, row: row, makeIfNecessary: false) as? ProgressCellView {
            progressCell.configure(
                itemID: itemID,
                fraction: fraction,
                status: status,
                hasProgress: item.hasProgress
            )
        }
        if let statusCell = tableView.view(atColumn: statusColumnIndex, row: row, makeIfNecessary: false) as? StatusCellView {
            statusCell.configure(
                status: status,
                stage: stage,
                detail: item.detail,
                localization: store.localization
            )
        }
    }

    /// 33ms coalesced batch reload for `--probe` bursts across 400–1,000+ rows.
    private func enqueueProbeCoalescedUpdate(ids: Set<UUID>) {
        pendingProbeIDs.formUnion(ids)
        guard probeFlushTask == nil else { return }
        probeFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(33))
            guard !Task.isCancelled else { return }
            self?.flushCoalescedProbeUpdates()
        }
    }

    private func flushCoalescedProbeUpdates() {
        probeFlushTask?.cancel()
        probeFlushTask = nil
        let ids = pendingProbeIDs
        pendingProbeIDs.removeAll(keepingCapacity: true)
        guard !ids.isEmpty else { return }

        rebuildVisibleRowIndexMap()
        var rows = IndexSet()
        for id in ids {
            if let row = visibleRowByID[id] {
                rows.insert(row)
            }
        }
        guard !rows.isEmpty else { return }
        tableView.reloadData(forRowIndexes: rows, columnIndexes: metadataColumnIndexes)
    }

    private func refreshCheckboxEnabledStates() {
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        guard visibleRange.length > 0 else { return }
        let upper = min(visibleRange.location + visibleRange.length, store.visibleItems.count)
        for row in visibleRange.location..<upper {
            if let cell = tableView.view(atColumn: checkColumnIndex, row: row, makeIfNecessary: false) as? CheckboxCellView {
                let item = store.visibleItems[row]
                cell.configure(itemID: item.id, isChecked: item.isChecked, isEnabled: !store.isRunningJobs)
            }
        }
    }

    // MARK: - NSTableViewDataSource

    public func numberOfRows(in tableView: NSTableView) -> Int {
        store.visibleItems.count
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first,
              let keyName = descriptor.key,
              let sortKey = QueueSortKey(rawValue: keyName) else { return }
        store.setSort(key: sortKey, ascending: descriptor.ascending)
    }

    // MARK: - NSTableViewDelegate

    public func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if tableColumn.identifier == ColumnID.check {
            guard !store.isRunningJobs else { return }
            store.toggleAllVisibleChecked()
        }
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection else { return }
        let items = store.visibleItems
        var ids = Set<UUID>()
        for idx in tableView.selectedRowIndexes where idx >= 0 && idx < items.count {
            ids.insert(items[idx].id)
        }
        // Strictly updates Inspector focus ONLY — never touches item.isChecked!
        store.setSelectedItemIDs(ids)
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let colID = tableColumn?.identifier,
              row >= 0, row < store.visibleItems.count else { return nil }
        let item = store.visibleItems[row]

        switch colID {
        case ColumnID.check:
            let cell = (tableView.makeView(withIdentifier: CheckboxCellView.identifier, owner: self) as? CheckboxCellView)
                ?? CheckboxCellView()
            cell.configure(itemID: item.id, isChecked: item.isChecked, isEnabled: !store.isRunningJobs)
            cell.onToggle = { [weak self] id, isChecked, shiftHeld in
                self?.store.setChecked(isChecked, forItemID: id, extendRange: shiftHeld)
            }
            return cell

        case ColumnID.name:
            let cell = (tableView.makeView(withIdentifier: NameCellView.identifier, owner: self) as? NameCellView)
                ?? NameCellView()
            cell.configure(item: item, localization: store.localization)
            return cell

        case ColumnID.size:
            let cell = (tableView.makeView(withIdentifier: MonospaceTextCellView.sizeIdentifier, owner: self) as? MonospaceTextCellView)
                ?? MonospaceTextCellView(identifier: MonospaceTextCellView.sizeIdentifier, alignment: .right)
            cell.configure(text: CharlotteFormatters.formatSize(item.sizeBytes))
            return cell

        case ColumnID.version:
            let cell = (tableView.makeView(withIdentifier: MonospaceTextCellView.versionIdentifier, owner: self) as? MonospaceTextCellView)
                ?? MonospaceTextCellView(identifier: MonospaceTextCellView.versionIdentifier, alignment: .left)
            let versionText: String
            if let v = item.version, !v.isEmpty {
                versionText = v
            } else {
                versionText = item.isProbed ? "?" : ""
            }
            cell.configure(text: versionText)
            return cell

        case ColumnID.key:
            let cell = (tableView.makeView(withIdentifier: KeyCellView.identifier, owner: self) as? KeyCellView)
                ?? KeyCellView()
            cell.configure(item: item, localization: store.localization)
            return cell

        case ColumnID.subtitles:
            let cell = (tableView.makeView(withIdentifier: SubtitlesCellView.identifier, owner: self) as? SubtitlesCellView)
                ?? SubtitlesCellView()
            cell.configure(item: item, localization: store.localization)
            return cell

        case ColumnID.status:
            let cell = (tableView.makeView(withIdentifier: StatusCellView.identifier, owner: self) as? StatusCellView)
                ?? StatusCellView()
            cell.configure(
                status: item.status,
                stage: item.stage,
                detail: item.detail,
                localization: store.localization
            )
            return cell

        case ColumnID.progress:
            let cell = (tableView.makeView(withIdentifier: ProgressCellView.identifier, owner: self) as? ProgressCellView)
                ?? ProgressCellView()
            cell.configure(
                itemID: item.id,
                fraction: item.progress,
                status: item.status,
                hasProgress: item.hasProgress
            )
            return cell

        default:
            return nil
        }
    }

    // MARK: - Context Menu & Keyboard Actions

    private func toggleCheckedForSelectedRows() {
        guard !store.isRunningJobs, !store.selectedItemIDs.isEmpty else { return }
        store.toggleChecked(forItemIDs: store.selectedItemIDs)
    }

    private func removeSelectedRows() {
        guard store.canRunEngine, !store.selectedItemIDs.isEmpty else { return }
        store.removeItems(withIDs: store.selectedItemIDs)
    }

    private func resolveContextTargets(forClickedRow row: Int) -> [QueueItem] {
        let items = store.visibleItems
        if row >= 0, row < items.count {
            if tableView.selectedRowIndexes.contains(row) {
                return tableView.selectedRowIndexes.compactMap { $0 < items.count ? items[$0] : nil }
            }
            return [items[row]]
        }
        return store.selectedItems
    }

    private func buildContextMenu(forClickedRow row: Int) -> NSMenu? {
        let targets = resolveContextTargets(forClickedRow: row)
        guard !targets.isEmpty else { return nil }

        let loc = store.localization
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Batch check / uncheck (independent of selection)
        let anyUnchecked = targets.contains { !$0.isChecked }
        let checkItem = makeActionItem(
            title: anyUnchecked ? loc.gui("MAC_QUEUE_CHECK_FOR_BATCH") : loc.gui("MAC_QUEUE_UNCHECK_FROM_BATCH"),
            symbol: anyUnchecked ? "checkmark.square" : "square",
            enabled: !store.isRunningJobs
        ) { [weak self] in
            guard let self else { return }
            for target in targets {
                self.store.setChecked(anyUnchecked, forItemID: target.id)
            }
        }
        menu.addItem(checkItem)

        let uncheckAllItem = makeActionItem(
            title: loc.gui("UNCHECK_ALL"),
            symbol: "minus.square",
            enabled: !store.isRunningJobs && !store.checkedItems.isEmpty
        ) { [weak self] in
            self?.store.uncheckAll()
        }
        menu.addItem(uncheckAllItem)

        menu.addItem(.separator())

        // Convert single/target items immediately
        let runTitle = targets.count == 1 ? "\(loc.gui("START")) (\(targets[0].fileName))" : "\(loc.gui("START")) (\(targets.count))"
        menu.addItem(makeActionItem(
            title: runTitle,
            symbol: "play.fill",
            enabled: store.canRunEngine
        ) { [weak self] in
            self?.store.startConversion(items: targets)
        })

        // v3.0.2 NotEncoded explicit Re-encode (Overwrite) action
        let notEncodedTargets = targets.filter { $0.status == .notEncoded }
        if !notEncodedTargets.isEmpty {
            let reencodeItem = makeActionItem(
                title: loc.gui("MAC_QUEUE_REENCODE_OVERWRITE"),
                symbol: "arrow.trianglehead.2.clockwise.rotate.90",
                enabled: store.canRunEngine
            ) { [weak self] in
                self?.store.reencodeOverwrite(items: notEncodedTargets)
            }
            reencodeItem.preferredImageVisibility = .visible
            menu.addItem(reencodeItem)
        }

        menu.addItem(.separator())

        // Key actions
        menu.addItem(makeActionItem(
            title: loc.gui("RECOVER_KEY"),
            symbol: "key.viewfinder",
            enabled: store.canRunEngine && targets.contains { !$0.streamCipher }
        ) { [weak self] in
            self?.store.recoverKeys(for: targets)
        })

        let singleTarget = targets.count == 1 ? targets[0] : nil
        menu.addItem(makeActionItem(
            title: loc.gui("SET_KEY_MANUALLY"),
            symbol: "key",
            enabled: store.canRunEngine && singleTarget != nil
        ) { [weak self] in
            if let singleTarget {
                self?.onRequestManualKey?(singleTarget)
            }
        })

        menu.addItem(makeActionItem(
            title: loc.gui("COPY_VIDEO_KEY"),
            symbol: "doc.on.doc",
            enabled: singleTarget?.videoKey != nil
        ) {
            if let key = singleTarget?.videoKey {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(key, forType: .string)
            }
        })

        menu.addItem(makeActionItem(
            title: loc.gui("RETRY_FAILED"),
            symbol: "arrow.clockwise",
            enabled: store.canRunEngine && !store.failedItems.isEmpty
        ) { [weak self] in
            self?.store.retryFailed()
        })

        menu.addItem(.separator())

        // Reveal / Open Output
        if let singleTarget, singleTarget.outputPath != nil {
            menu.addItem(makeActionItem(
                title: loc.gui("MAC_QUEUE_REVEAL_OUTPUT"),
                symbol: "folder",
                enabled: true
            ) { [weak self] in
                self?.onRequestRevealOutput?(singleTarget)
            })
        } else {
            menu.addItem(makeActionItem(
                title: loc.gui("OPEN_OUTPUT_FOLDER"),
                symbol: "folder",
                enabled: true
            ) { [weak self] in
                self?.onRequestOpenOutputFolder?()
            })
        }

        if let singleTarget {
            menu.addItem(makeActionItem(
                title: loc.gui("MAC_QUEUE_REVEAL_SOURCE"),
                symbol: "doc.viewfinder",
                enabled: FileManager.default.fileExists(atPath: singleTarget.url.path)
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([singleTarget.url])
            })
        }

        menu.addItem(.separator())

        menu.addItem(makeActionItem(
            title: loc.gui("REMOVE_FROM_QUEUE"),
            symbol: "trash",
            enabled: store.canRunEngine
        ) { [weak self] in
            self?.store.removeItems(withIDs: Set(targets.map(\.id)))
        })

        return menu
    }

    private func makeActionItem(
        title: String,
        symbol: String,
        enabled: Bool,
        handler: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let closureTarget = MenuClosureTarget(handler: handler)
        let item = NSMenuItem(
            title: title,
            action: #selector(MenuClosureTarget.invoke),
            keyEquivalent: ""
        )
        item.target = closureTarget
        item.representedObject = closureTarget
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = enabled
        return item
    }
}

/// Retains a `@MainActor` closure (and optional dynamic validator) on an `NSMenuItem`'s `representedObject`.
@MainActor
public final class MenuClosureTarget: NSObject, NSMenuItemValidation {
    private let validator: (@MainActor () -> Bool)?
    private let handler: @MainActor () -> Void

    public init(
        validator: (@MainActor () -> Bool)? = nil,
        handler: @escaping @MainActor () -> Void
    ) {
        self.validator = validator
        self.handler = handler
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validator?() ?? true
    }

    @objc public func invoke() {
        handler()
    }
}
