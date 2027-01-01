// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// Fixed-height docked bottom Output/Run bar pinned below `WorkspaceSplitViewController`
/// inside `WorkspaceContainerViewController` so it never overlaps the Queue table or Log drawer.
///
/// Serves as the single canonical output destination picker sharing `settings.outputDirectory`.
@MainActor
public final class OutputRunBarAccessoryController: NSViewController, NSTextFieldDelegate {
    public let store: MainStore

    private let folderIcon = NSImageView()
    private let outputLabel = NSTextField(labelWithString: "")
    private let outputField = NSTextField()
    private let browseButton = NSButton(title: "", target: nil, action: nil)
    private let skipButton = NSButton(title: "", target: nil, action: nil)
    private let primaryButton = NSButton(title: "", target: nil, action: nil)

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
        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 720, height: 52))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.material = .headerView
        container.blendingMode = .withinWindow
        container.state = .followsWindowActiveState
        view = container

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        folderIcon.translatesAutoresizingMaskIntoConstraints = false
        folderIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        folderIcon.contentTintColor = .secondaryLabelColor
        folderIcon.setContentHuggingPriority(.required, for: .horizontal)
        folderIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        outputLabel.translatesAutoresizingMaskIntoConstraints = false
        outputLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        outputLabel.textColor = .secondaryLabelColor
        outputLabel.setContentHuggingPriority(.required, for: .horizontal)
        outputLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        outputField.translatesAutoresizingMaskIntoConstraints = false
        outputField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        outputField.usesSingleLineMode = true
        outputField.lineBreakMode = .byTruncatingMiddle
        outputField.cell?.wraps = false
        outputField.cell?.isScrollable = true
        outputField.isAutomaticTextCompletionEnabled = false
        outputField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        outputField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        outputField.delegate = self

        browseButton.translatesAutoresizingMaskIntoConstraints = false
        browseButton.bezelStyle = .push
        browseButton.target = self
        browseButton.action = #selector(browseOutputFolder(_:))
        browseButton.setContentHuggingPriority(.required, for: .horizontal)
        browseButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        skipButton.translatesAutoresizingMaskIntoConstraints = false
        skipButton.bezelStyle = .push
        skipButton.target = self
        skipButton.action = #selector(skipCurrentFile(_:))
        skipButton.isHidden = true
        skipButton.setContentHuggingPriority(.required, for: .horizontal)
        skipButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        primaryButton.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.bezelStyle = .push
        primaryButton.borderShape = .capsule
        primaryButton.tintProminence = .primary
        primaryButton.keyEquivalent = "\r"
        primaryButton.target = self
        primaryButton.action = #selector(primaryActionPressed(_:))
        primaryButton.setContentHuggingPriority(.required, for: .horizontal)
        primaryButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [folderIcon, outputLabel, outputField, browseButton, skipButton, primaryButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(5, after: folderIcon)

        container.addSubview(separator)
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 52),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.topAnchor.constraint(equalTo: container.topAnchor),

            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            outputField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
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
        observerIDs.append(store.observeSettings { [weak self] in self?.syncFromStore() })
        observerIDs.append(store.observeLocale { [weak self] _ in
            self?.reapplyLocalization()
            self?.syncFromStore()
        })
    }

    public func reapplyLocalization() {
        let loc = store.localization
        let outputTitle = loc.gui("OUTPUT")
        folderIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: outputTitle)
        outputLabel.stringValue = "\(outputTitle):"
        outputField.setAccessibilityLabel(outputTitle)
        browseButton.title = loc.gui("BROWSE")
        browseButton.toolTip = loc.gui("CHOOSE_OUTPUT_TIP")
        skipButton.title = loc.gui("SKIP_FILE")
        skipButton.toolTip = loc.gui("SKIP_FILE_TIP")
    }

    /// Commits any pending output path edit before launching a batch run.
    public func commitPendingOutputPath() {
        guard isViewLoaded else { return }
        let current = outputField.stringValue
        if current != store.settings.outputDirectory {
            store.setOutputDirectory(current)
        }
    }

    private func syncFromStore() {
        guard isViewLoaded else { return }
        let loc = store.localization
        if outputField.currentEditor() == nil {
            outputField.stringValue = store.settings.outputDirectory
        }
        outputField.toolTip = store.resolvedOutputDirectoryURL.path
        let idle = !store.isBusy
        outputField.isEnabled = idle
        browseButton.isEnabled = idle

        if store.isRunningJobs {
            skipButton.isHidden = false
            skipButton.isEnabled = !store.isStopping && store.currentJobFileName != nil
            primaryButton.isEnabled = true
            primaryButton.tintProminence = .secondary
            primaryButton.hasDestructiveAction = true
            primaryButton.title = store.isStopping ? loc.gui("FORCE_STOP") : loc.gui("CANCEL")
            primaryButton.image = NSImage(
                systemSymbolName: store.isStopping ? "octagon.fill" : "stop.fill",
                accessibilityDescription: nil
            )
            primaryButton.imagePosition = .imageLeading
        } else if store.activity == .probing {
            skipButton.isHidden = true
            primaryButton.isEnabled = true
            primaryButton.tintProminence = .secondary
            primaryButton.hasDestructiveAction = false
            primaryButton.title = loc.gui("CANCEL")
            primaryButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
            primaryButton.imagePosition = .imageLeading
        } else {
            skipButton.isHidden = true
            primaryButton.tintProminence = .primary
            primaryButton.hasDestructiveAction = false
            primaryButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
            primaryButton.imagePosition = .imageLeading

            switch store.runButtonScope {
            case .checked(let count):
                primaryButton.title = loc.gui("START_CHECKED", values: ["count": String(count)])
                primaryButton.isEnabled = true
            case .matching(let count):
                primaryButton.title = "\(loc.gui("START")) (\(count))"
                primaryButton.isEnabled = true
            case .all(let count):
                primaryButton.title = count > 0 ? "\(loc.gui("START")) (\(count))" : loc.gui("START")
                primaryButton.isEnabled = count > 0
            case .empty:
                primaryButton.title = loc.gui("START")
                primaryButton.isEnabled = false
            }
        }
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidEndEditing(_ obj: Notification) {
        commitPendingOutputPath()
    }

    // MARK: - Actions

    @objc private func browseOutputFolder(_ sender: Any?) {
        guard !store.isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.resolvedOutputDirectoryURL
        panel.prompt = store.localization.gui("OK")

        if let window = view.window {
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.store.isBusy else { return }
                    self.store.setOutputDirectory(url.path)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            store.setOutputDirectory(url.path)
        }
    }

    @objc private func skipCurrentFile(_ sender: Any?) {
        store.skipCurrentFile()
    }

    @objc private func primaryActionPressed(_ sender: Any?) {
        commitPendingOutputPath()
        if store.isBusy {
            store.cancelOrForceStop()
        } else {
            store.startConversion()
        }
    }
}
