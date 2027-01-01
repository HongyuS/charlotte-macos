// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// Inner vertical `NSSplitViewController` pairing the main cutscene queue (`QueueViewController`)
/// with the collapsible bottom Log drawer (`LogViewController`).
@MainActor
public final class WorkspaceSplitViewController: NSSplitViewController {
    public let store: MainStore
    public let queueViewController: QueueViewController
    public let logViewController: LogViewController
    public let filterBannerAccessoryController: FilterBannerAccessoryController

    public private(set) var queueSplitItem: NSSplitViewItem!
    public private(set) var logSplitItem: NSSplitViewItem!

    public init(store: MainStore) {
        self.store = store
        self.queueViewController = QueueViewController(store: store)
        self.logViewController = LogViewController(store: store)
        self.filterBannerAccessoryController = FilterBannerAccessoryController(store: store)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()

        splitView.isVertical = false
        splitView.dividerStyle = .thin
        splitView.autosaveName = NSSplitView.AutosaveName("CharlotteWorkspaceSplit")

        let qItem = NSSplitViewItem(viewController: queueViewController)
        qItem.minimumThickness = 220
        qItem.holdingPriority = .defaultLow
        qItem.topAlignedAccessoryViewControllers = [filterBannerAccessoryController]
        queueSplitItem = qItem

        let lItem = NSSplitViewItem(viewController: logViewController)
        lItem.minimumThickness = 110
        lItem.maximumThickness = 420
        lItem.canCollapse = true
        lItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        lItem.holdingPriority = .defaultHigh
        lItem.isCollapsed = false
        logSplitItem = lItem

        addSplitViewItem(qItem)
        addSplitViewItem(lItem)
    }

    public var isLogCollapsed: Bool {
        logSplitItem?.isCollapsed ?? true
    }

    public func toggleLogDrawer(animated: Bool = true) {
        guard let logSplitItem else { return }
        let targetCollapsed = !logSplitItem.isCollapsed
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            logSplitItem.animator().isCollapsed = targetCollapsed
        } else {
            logSplitItem.isCollapsed = targetCollapsed
        }
        if !targetCollapsed {
            store.markLogRead()
            logViewController.scrollToBottom()
        }
    }

    public func cleanupObservers() {
        queueViewController.cleanupObservers()
        logViewController.cleanupObservers()
        filterBannerAccessoryController.cleanupObservers()
    }
}
