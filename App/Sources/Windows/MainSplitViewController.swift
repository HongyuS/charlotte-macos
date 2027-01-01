// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// Concentric-corner macOS 27 drop overlay card hosted inside an `NSGlassEffectView`.
@MainActor
private final class DropOverlayCardView: NSView {
    override var cornerConfiguration: NSViewCornerConfiguration? {
        .uniformCorners(radius: .containerConcentric(16))
    }
}

/// Window-level `NSDraggingDestination` overlay view hosted on `MainSplitViewController.view`
/// without intercepting normal mouse events or flickering across child table/log boundaries.
@MainActor
public final class DropHostView: NSView {
    public var canAcceptDrop: (() -> Bool)?
    public var onDropURLs: (([URL]) -> Void)?

    private let overlayGlass = NSGlassEffectView()
    private let cardView = DropOverlayCardView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private var isDragHighlighted = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        configureOverlay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Pass all normal pointer events straight through to the underlying split view hierarchy.
    /// Window-level file drag callbacks are forwarded by `MainWindowController`'s window subclass.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public func updateOverlayCopy(title: String, hint: String) {
        titleLabel.stringValue = title
        hintLabel.stringValue = hint
    }

    private func configureOverlay() {
        overlayGlass.translatesAutoresizingMaskIntoConstraints = false
        overlayGlass.style = .regular
        overlayGlass.cornerRadius = 18
        overlayGlass.isHidden = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 34, weight: .regular)
        icon.contentTintColor = CharlotteTheme.accent

        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.alignment = .center
        hintLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center

        let stack = NSStackView(views: [icon, titleLabel, hintLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -32),
            stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -24),
        ])

        overlayGlass.contentView = cardView
        addSubview(overlayGlass, positioned: .above, relativeTo: nil)

        NSLayoutConstraint.activate([
            overlayGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            overlayGlass.centerYAnchor.constraint(equalTo: centerYAnchor),
            overlayGlass.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
        ])
    }

    public func ensureOverlayOnTop() {
        if overlayGlass.superview === self {
            addSubview(overlayGlass, positioned: .above, relativeTo: nil)
        }
    }

    private func setHighlighted(_ active: Bool) {
        guard isDragHighlighted != active else { return }
        isDragHighlighted = active
        ensureOverlayOnTop()
        overlayGlass.isHidden = !active
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptDrop?() ?? true,
              !extractFileURLs(from: sender).isEmpty else {
            return []
        }
        setHighlighted(true)
        return .copy
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptDrop?() ?? true else {
            setHighlighted(false)
            return []
        }
        return .copy
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setHighlighted(false)
    }

    public override func draggingEnded(_ sender: any NSDraggingInfo) {
        setHighlighted(false)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setHighlighted(false)
        guard canAcceptDrop?() ?? true else { return false }
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDropURLs?(urls)
        return true
    }

    private func extractFileURLs(from draggingInfo: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let objects = draggingInfo.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [URL] else {
            return []
        }
        return objects
    }
}

/// Vertical container pairing `WorkspaceSplitViewController` (top, flexible height) and the
/// fixed-height docked `OutputRunBarAccessoryController` (bottom) with zero overlap.
@MainActor
public final class WorkspaceContainerViewController: NSViewController {
    public let workspaceSplitViewController: WorkspaceSplitViewController
    public let outputRunBarAccessoryController: OutputRunBarAccessoryController

    public init(
        workspaceSplitViewController: WorkspaceSplitViewController,
        outputRunBarAccessoryController: OutputRunBarAccessoryController
    ) {
        self.workspaceSplitViewController = workspaceSplitViewController
        self.outputRunBarAccessoryController = outputRunBarAccessoryController
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 880, height: 800))
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        addChild(workspaceSplitViewController)
        addChild(outputRunBarAccessoryController)

        let workspaceView = workspaceSplitViewController.view
        workspaceView.translatesAutoresizingMaskIntoConstraints = false

        let outputBarView = outputRunBarAccessoryController.view
        outputBarView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(workspaceView)
        root.addSubview(outputBarView)

        NSLayoutConstraint.activate([
            workspaceView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            workspaceView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            workspaceView.topAnchor.constraint(equalTo: root.topAnchor),
            workspaceView.bottomAnchor.constraint(equalTo: outputBarView.topAnchor),

            outputBarView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outputBarView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            outputBarView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }
}

/// Outer horizontal `NSSplitViewController` pairing `WorkspaceContainerViewController`
/// (`WorkspaceSplitViewController` stacked cleanly above docked `OutputRunBarAccessoryController`)
/// and the full-height right-side `NSSplitViewItem(inspectorWithViewController: InspectorViewController)`.
@MainActor
public final class MainSplitViewController: NSSplitViewController {
    public let store: MainStore
    public let workspaceSplitViewController: WorkspaceSplitViewController
    public let inspectorViewController: InspectorViewController
    public let outputRunBarAccessoryController: OutputRunBarAccessoryController
    public let workspaceContainerViewController: WorkspaceContainerViewController

    public private(set) var workspaceItem: NSSplitViewItem!
    public private(set) var inspectorItem: NSSplitViewItem!

    public init(store: MainStore) {
        self.store = store
        self.workspaceSplitViewController = WorkspaceSplitViewController(store: store)
        self.inspectorViewController = InspectorViewController(store: store)
        self.outputRunBarAccessoryController = OutputRunBarAccessoryController(store: store)
        self.workspaceContainerViewController = WorkspaceContainerViewController(
            workspaceSplitViewController: self.workspaceSplitViewController,
            outputRunBarAccessoryController: self.outputRunBarAccessoryController
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.autosaveName = NSSplitView.AutosaveName("CharlotteMainSplit")

        let wsItem = NSSplitViewItem(viewController: workspaceContainerViewController)
        wsItem.minimumThickness = 640
        wsItem.holdingPriority = .defaultLow
        workspaceItem = wsItem

        let inspItem = NSSplitViewItem(inspectorWithViewController: inspectorViewController)
        inspItem.minimumThickness = 270
        inspItem.maximumThickness = 360
        inspItem.canCollapse = true
        inspItem.allowsFullHeightLayout = true
        inspItem.canCollapseFromWindowResize = false
        inspectorItem = inspItem

        addSplitViewItem(wsItem)
        addSplitViewItem(inspItem)
    }

    public func cleanupObservers() {
        workspaceSplitViewController.cleanupObservers()
        inspectorViewController.cleanupObservers()
        outputRunBarAccessoryController.cleanupObservers()
    }
}
