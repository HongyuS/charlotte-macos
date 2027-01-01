// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import Foundation

/// Read-only `NSTextView` with a strict 3-item context menu (`Copy`, `Copy All`, `Clear`)
/// eliminating macOS Spellcheck / Substitutions / Writing Tools clutter.
@MainActor
public final class LogTextView: NSTextView {
    public var onCopyAll: (() -> Void)?
    public var onClearLog: (() -> Void)?
    public var localizedCopyTitle: String = ""
    public var localizedCopyAllTitle: String = ""
    public var localizedClearTitle: String = ""

    public override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let copyItem = NSMenuItem(title: localizedCopyTitle, action: #selector(copySelectionOrAll(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.isEnabled = !string.isEmpty
        menu.addItem(copyItem)

        let copyAllItem = NSMenuItem(title: localizedCopyAllTitle, action: #selector(invokeCopyAll(_:)), keyEquivalent: "")
        copyAllItem.target = self
        copyAllItem.isEnabled = !string.isEmpty
        menu.addItem(copyAllItem)

        menu.addItem(.separator())

        let clearItem = NSMenuItem(title: localizedClearTitle, action: #selector(invokeClear(_:)), keyEquivalent: "")
        clearItem.target = self
        clearItem.isEnabled = !string.isEmpty
        menu.addItem(clearItem)

        return menu
    }

    @objc private func copySelectionOrAll(_ sender: Any?) {
        if selectedRange().length > 0 {
            copy(sender)
        } else {
            onCopyAll?()
        }
    }

    @objc private func invokeCopyAll(_ sender: Any?) {
        onCopyAll?()
    }

    @objc private func invokeClear(_ sender: Any?) {
        onClearLog?()
    }
}

/// Collapsible bottom Log drawer with O(1) incremental `textStorage.append`, `allowsNonContiguousLayout`,
/// chunked 2,000-line ring pruning, and smart bottom-pin auto-scroll.
@MainActor
public final class LogViewController: NSViewController {
    public let store: MainStore

    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let copyAllButton = NSButton(title: "", target: nil, action: nil)
    private let clearButton = NSButton(title: "", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let textView = LogTextView()

    private var renderedLineCount = 0
    private var lastRenderedSequenceID: UInt64 = 0
    private var isPinnedToBottom = true
    private var isProgrammaticScroll = false
    private var lastClipSize: NSSize = .zero
    private var observerIDs: [UUID] = []

    public init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 180))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .tertiaryLabelColor

        copyAllButton.translatesAutoresizingMaskIntoConstraints = false
        copyAllButton.bezelStyle = .accessoryBarAction
        copyAllButton.controlSize = .small
        copyAllButton.target = self
        copyAllButton.action = #selector(copyAll(_:))

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.bezelStyle = .accessoryBarAction
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearLog(_:))

        let headerStack = NSStackView(views: [titleLabel, countLabel, NSView(), copyAllButton, clearButton])
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 8
        header.addSubview(headerStack)

        let headerSeparator = NSBox()
        headerSeparator.boxType = .separator
        headerSeparator.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerSeparator)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.writingToolsBehavior = .none
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 700, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.onCopyAll = { [weak self] in self?.copyAll(nil) }
        textView.onClearLog = { [weak self] in self?.clearLog(nil) }

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipViewBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        root.addSubview(header)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 28),

            headerStack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            headerStack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            headerStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            headerSeparator.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            headerSeparator.bottomAnchor.constraint(equalTo: header.bottomAnchor),

            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        bindStore()
        reapplyLocalization()
        syncExistingEntries()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        let clipSize = scrollView.contentView.bounds.size
        if clipSize.width > 0, clipSize.height > 0, clipSize != lastClipSize {
            lastClipSize = clipSize
            if isPinnedToBottom {
                scrollToBottom()
            }
        }
    }

    public func cleanupObservers() {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    /// Ensures layout for the latest log entries and scrolls strictly to the bottom (with bottom inset padding).
    public func scrollToBottom() {
        guard isViewLoaded else { return }
        if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
            let contentWidth = max(1.0, scrollView.contentView.bounds.width)
            if abs(textView.frame.width - contentWidth) > 0.5 {
                var f = textView.frame
                f.size.width = contentWidth
                textView.frame = f
            }
            textContainer.containerSize = NSSize(
                width: max(1.0, contentWidth - textView.textContainerInset.width * 2),
                height: CGFloat.greatestFiniteMagnitude
            )
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let requiredHeight = ceil(usedRect.height + textView.textContainerInset.height * 2)
            let clipHeight = scrollView.contentView.bounds.height
            let targetHeight = max(requiredHeight, clipHeight)
            if abs(textView.frame.height - targetHeight) > 0.5 {
                var frame = textView.frame
                frame.size.height = targetHeight
                textView.frame = frame
            }
        }

        let clipView = scrollView.contentView
        let maxY = max(0.0, textView.frame.height - clipView.bounds.height)
        isProgrammaticScroll = true
        clipView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(clipView)
        isProgrammaticScroll = false
        isPinnedToBottom = true
    }

    /// Scrolls to the bottom if the log view is currently pinned to the newest line (e.g., on drawer reveal).
    public func scrollToBottomIfPinned() {
        if isPinnedToBottom {
            scrollToBottom()
        }
    }

    @objc private func handleClipViewBoundsChanged(_ notification: Notification) {
        guard !isProgrammaticScroll else { return }
        isPinnedToBottom = isScrolledToBottom()
    }

    private func bindStore() {
        observerIDs.append(store.observeLog { [weak self] entry in
            self?.appendEntryIncremental(entry)
        })
        observerIDs.append(store.observeLogClear { [weak self] in
            self?.clearRenderedText()
        })
        observerIDs.append(store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
        })
    }

    public func reapplyLocalization() {
        let loc = store.localization
        titleLabel.stringValue = loc.gui("LOG")
        copyAllButton.title = loc.gui("COPY_ALL")
        clearButton.title = loc.gui("CLEAR")
        textView.localizedCopyTitle = loc.gui("COPY")
        textView.localizedCopyAllTitle = loc.gui("COPY_ALL")
        textView.localizedClearTitle = loc.gui("CLEAR")
        updateCountLabel()
    }

    private func syncExistingEntries() {
        let pending = store.logBuffer.entries(after: lastRenderedSequenceID)
        guard !pending.isEmpty else {
            updateCountLabel()
            return
        }
        for entry in pending {
            appendEntryIncremental(entry)
        }
    }

    private func appendEntryIncremental(_ entry: LogEntry) {
        guard entry.sequenceID > lastRenderedSequenceID,
              let storage = textView.textStorage else { return }
        lastRenderedSequenceID = entry.sequenceID

        let wasPinned = isPinnedToBottom || isScrolledToBottom()
        let prefix = renderedLineCount > 0 ? "\n" : ""
        let attr = attributedString(for: entry, prefix: prefix)

        storage.beginEditing()
        storage.append(attr)
        renderedLineCount += 1

        // Chunked amortization: prune oldest 100 lines once count exceeds 2,100.
        if renderedLineCount > LogBuffer.defaultCapacity + 100 {
            let ns = storage.string as NSString
            var linesRemoved = 0
            var cutOffset = 0
            while linesRemoved < 100 && cutOffset < ns.length {
                let range = ns.range(of: "\n", options: [], range: NSRange(location: cutOffset, length: ns.length - cutOffset))
                if range.location == NSNotFound {
                    break
                }
                cutOffset = range.location + range.length
                linesRemoved += 1
            }
            if cutOffset > 0 {
                storage.deleteCharacters(in: NSRange(location: 0, length: cutOffset))
                renderedLineCount = max(0, renderedLineCount - linesRemoved)
            }
        }
        storage.endEditing()

        if wasPinned {
            scrollToBottom()
        }
        updateCountLabel()
    }

    private func clearRenderedText() {
        if let storage = textView.textStorage {
            storage.beginEditing()
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        }
        renderedLineCount = 0
        isPinnedToBottom = true
        updateCountLabel()
    }

    private func isScrolledToBottom() -> Bool {
        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.frame.height
        return clipBounds.maxY >= (docHeight - 8.0)
    }

    private func attributedString(for entry: LogEntry, prefix: String) -> NSAttributedString {
        let color: NSColor
        switch entry.level {
        case .debug: color = .tertiaryLabelColor
        case .info: color = .labelColor
        case .warning: color = CharlotteTheme.warning
        case .error: color = CharlotteTheme.error
        }
        return NSAttributedString(
            string: prefix + entry.formattedLine,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: color,
            ]
        )
    }

    private func updateCountLabel() {
        countLabel.stringValue = "\(store.logBuffer.count) / \(store.logBuffer.capacity)"
        let hasText = store.logBuffer.count > 0
        copyAllButton.isEnabled = hasText
        clearButton.isEnabled = hasText
    }

    @objc private func copyAll(_ sender: Any?) {
        let text = store.logBuffer.allFormattedText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func clearLog(_ sender: Any?) {
        store.clearLog()
    }
}
