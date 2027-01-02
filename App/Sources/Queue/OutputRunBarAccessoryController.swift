// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Fixed-height docked bottom Output/Run bar pinned below `WorkspaceSplitViewController`
/// inside `WorkspaceContainerViewController` so it never overlaps the Queue table or Log drawer.
///
/// Serves as the single canonical output destination picker sharing `settings.outputDirectory`
/// alongside a compact one-click video quality preset switcher synced with Settings.
@MainActor
public final class OutputRunBarAccessoryController: NSViewController, NSTextFieldDelegate {
    private enum QualityMenuTag {
        static let custom = 4
        static let openSettings = 99
    }

    public let store: MainStore
    public var onOpenVideoSettings: (() -> Void)?

    private let folderIcon = NSImageView()
    private let outputLabel = NSTextField(labelWithString: "")
    private let outputField = NSTextField()
    private let browseButton = NSButton(title: "", target: nil, action: nil)
    internal let qualityPresetPopup = NSPopUpButton(title: "", pullDownMenu: NSMenu())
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
        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 720, height: 58))
        container.translatesAutoresizingMaskIntoConstraints = false
        container.material = .headerView
        container.blendingMode = .withinWindow
        container.state = .followsWindowActiveState
        view = container

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let groupDivider = NSBox()
        groupDivider.boxType = .separator
        groupDivider.translatesAutoresizingMaskIntoConstraints = false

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

        qualityPresetPopup.translatesAutoresizingMaskIntoConstraints = false
        qualityPresetPopup.autoenablesItems = false
        qualityPresetPopup.setContentHuggingPriority(.required, for: .horizontal)
        qualityPresetPopup.setContentCompressionResistancePriority(.required, for: .horizontal)

        skipButton.translatesAutoresizingMaskIntoConstraints = false
        skipButton.bezelStyle = .glass
        skipButton.borderShape = .capsule
        skipButton.controlSize = .large
        skipButton.tintProminence = .none
        skipButton.target = self
        skipButton.action = #selector(skipCurrentFile(_:))
        skipButton.isHidden = true
        skipButton.setContentHuggingPriority(.required, for: .horizontal)
        skipButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        primaryButton.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.bezelStyle = .glass
        primaryButton.borderShape = .capsule
        primaryButton.controlSize = .large
        primaryButton.tintProminence = .primary
        primaryButton.imageHugsTitle = true
        primaryButton.keyEquivalent = "\r"
        primaryButton.target = self
        primaryButton.action = #selector(primaryActionPressed(_:))
        primaryButton.setContentHuggingPriority(.required, for: .horizontal)
        primaryButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [folderIcon, outputLabel, outputField, browseButton, groupDivider, qualityPresetPopup, skipButton, primaryButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(5, after: folderIcon)
        stack.setCustomSpacing(12, after: browseButton)
        stack.setCustomSpacing(12, after: groupDivider)
        stack.setCustomSpacing(10, after: qualityPresetPopup)

        container.addSubview(separator)
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 58),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.topAnchor.constraint(equalTo: container.topAnchor),

            groupDivider.widthAnchor.constraint(equalToConstant: 1),
            groupDivider.heightAnchor.constraint(equalToConstant: 22),

            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            outputField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            primaryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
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
        qualityPresetPopup.setAccessibilityLabel(loc.gui("MAC_VIDEO_SECTION_PRESET"))
        skipButton.title = loc.gui("SKIP_FILE")
        skipButton.toolTip = loc.gui("SKIP_FILE_TIP")
        rebuildQualityPresetMenu()
    }

    private func rebuildQualityPresetMenu() {
        guard isViewLoaded else { return }
        let loc = store.localization
        let opts = store.settings.options
        let activePreset = opts.videoQualityPreset
        let liveSpec = VideoQualityPresentation.liveSpec(for: opts, localization: loc)

        let menu = NSMenu()
        menu.autoenablesItems = false

        for (index, preset) in VideoQualityPreset.selectablePresets.enumerated() {
            let item = NSMenuItem(
                title: VideoQualityPresentation.title(for: preset, localization: loc),
                action: #selector(qualityPresetItemSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = index
            item.state = (preset == activePreset) ? .on : .off
            item.subtitle = VideoQualityPresentation.menuSubtitle(for: preset, localization: loc)
            menu.addItem(item)
        }

        if activePreset == .custom {
            menu.addItem(.separator())
            let customItem = NSMenuItem(
                title: VideoQualityPresentation.title(for: .custom, localization: loc),
                action: nil,
                keyEquivalent: ""
            )
            customItem.tag = QualityMenuTag.custom
            customItem.state = .on
            customItem.subtitle = liveSpec
            menu.addItem(customItem)
        }

        menu.addItem(.separator())
        let openSettingsItem = NSMenuItem(
            title: loc.gui("MAC_VIDEO_OPEN_SETTINGS_MENU"),
            action: #selector(openVideoSettingsSelected(_:)),
            keyEquivalent: ""
        )
        openSettingsItem.target = self
        openSettingsItem.tag = QualityMenuTag.openSettings
        menu.addItem(openSettingsItem)

        qualityPresetPopup.menu = menu
        // AppKit's NSPopUpButtonCell.setMenu(_:) hides item 0 on pull-down buttons even when
        // usesItemFromMenu == false; explicitly keep item 0 ("Original") visible in the menu.
        menu.items.first?.isHidden = false
        qualityPresetPopup.title = VideoQualityPresentation.title(for: activePreset, localization: loc)
        qualityPresetPopup.invalidateIntrinsicContentSize()
        qualityPresetPopup.toolTip = loc.gui("MAC_VIDEO_PRESET_POPUP_TIP", values: ["spec": liveSpec])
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
        qualityPresetPopup.isEnabled = idle
        rebuildQualityPresetMenu()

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

    @objc private func qualityPresetItemSelected(_ sender: NSMenuItem) {
        guard !store.isBusy else { return }
        let tag = sender.tag
        guard tag >= 0, tag < VideoQualityPreset.selectablePresets.count else { return }
        let preset = VideoQualityPreset.selectablePresets[tag]
        store.updateSettings { $0.options.apply(preset) }
    }

    @objc private func openVideoSettingsSelected(_ sender: NSMenuItem) {
        guard !store.isBusy else { return }
        onOpenVideoSettings?()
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
