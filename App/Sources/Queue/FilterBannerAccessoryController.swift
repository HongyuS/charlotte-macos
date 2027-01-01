// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// Top filter/probe accessory mounted on the Queue split-view item via
/// `topAlignedAccessoryViewControllers` with `preferredScrollEdgeEffectStyle = .softStyle`.
@MainActor
public final class FilterBannerAccessoryController: NSSplitViewItemAccessoryViewController {
    public let store: MainStore

    private let summaryLabel = NSTextField(labelWithString: "")
    private let scopeControl = NSSegmentedControl()
    private let clearButton = NSButton(title: "", target: nil, action: nil)
    private let probeIndicator = NSProgressIndicator()
    private var observerIDs: [UUID] = []

    public init(store: MainStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        self.preferredScrollEdgeEffectStyle = .soft
        self.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 34))
        container.translatesAutoresizingMaskIntoConstraints = false
        view = container

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        scopeControl.translatesAutoresizingMaskIntoConstraints = false
        scopeControl.segmentStyle = .rounded
        scopeControl.trackingMode = .selectOne
        scopeControl.segmentCount = QueueFilterScope.allCases.count
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged(_:))
        scopeControl.controlSize = .small
        scopeControl.setContentHuggingPriority(.required, for: .horizontal)
        scopeControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.bezelStyle = .accessoryBarAction
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearFilter(_:))
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        clearButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        probeIndicator.translatesAutoresizingMaskIntoConstraints = false
        probeIndicator.style = .spinning
        probeIndicator.controlSize = .small
        probeIndicator.isIndeterminate = true
        probeIndicator.isDisplayedWhenStopped = false

        let stack = NSStackView(views: [probeIndicator, summaryLabel, NSView(), scopeControl, clearButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        container.addSubview(separator)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 34),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        bindStore()
        reapplyLocalization()
        syncFromStore()
    }

    public func cleanupObservers() {
        for id in observerIDs {
            store.removeObserver(id)
        }
        observerIDs.removeAll()
    }

    private func bindStore() {
        observerIDs.append(store.observeQueue { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeRunState { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
            self?.syncFromStore()
        })
    }

    public func reapplyLocalization() {
        let loc = store.localization
        scopeControl.setLabel(loc.gui("MAC_FILTER_ALL"), forSegment: 0)
        scopeControl.setLabel(loc.gui("MAC_FILTER_MISSING_KEY"), forSegment: 1)
        scopeControl.setLabel(loc.gui("MAC_FILTER_NOT_ENCODED"), forSegment: 2)
        scopeControl.setLabel(loc.gui("MAC_FILTER_ERRORS"), forSegment: 3)
        clearButton.title = loc.gui("CLEAR")
    }

    private func syncFromStore() {
        let loc = store.localization
        let showForProbe = (store.activity == .probing)
        let showForFilter = store.isFilterActive
        let shouldShow = showForProbe || showForFilter

        if shouldShow == isHidden {
            isHidden = !shouldShow
        }

        if showForProbe {
            probeIndicator.startAnimation(nil)
            summaryLabel.stringValue = loc.gui("MAC_QUEUE_PROBING_CUTSCENES", values: [
                "count": String(store.allItems.count),
            ])
        } else {
            probeIndicator.stopAnimation(nil)
            summaryLabel.stringValue = loc.gui("MAC_WINDOW_SUBTITLE_MATCHING", values: [
                "visible": String(store.visibleItems.count),
                "total": String(store.allItems.count),
            ])
        }

        if let idx = QueueFilterScope.allCases.firstIndex(of: store.filterScope) {
            scopeControl.selectedSegment = idx
        }
        clearButton.isHidden = !showForFilter
    }

    @objc private func scopeChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0, idx < QueueFilterScope.allCases.count else { return }
        store.setFilter(scope: QueueFilterScope.allCases[idx])
    }

    @objc private func clearFilter(_ sender: Any?) {
        store.clearFilter()
    }
}
