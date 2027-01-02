// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

// MARK: - Column 0 Tri-State Header Cell

/// Renders a centered native macOS tri-state checkbox inside the Column 0 `NSTableHeaderView`.
public final class TriStateCheckHeaderCell: NSTableHeaderCell {
    public var checkState: NSControl.StateValue = .off

    private let buttonCell: NSButtonCell = {
        let cell = NSButtonCell()
        cell.setButtonType(.switch)
        cell.allowsMixedState = true
        cell.title = ""
        cell.controlSize = .regular
        cell.imagePosition = .imageOnly
        return cell
    }()

    public override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    public override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        buttonCell.state = checkState
        let size = buttonCell.cellSize
        let centered = NSRect(
            x: cellFrame.midX - size.width / 2,
            y: cellFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        buttonCell.draw(withFrame: centered, in: controlView)
    }
}

// MARK: - Column 0 Batch Inclusion Checkbox Cell

@MainActor
public final class CheckboxCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueCheckboxCell")

    public var itemID: UUID?
    public var onToggle: ((_ itemID: UUID, _ isChecked: Bool, _ isShiftHeld: Bool) -> Void)?

    private let checkbox: NSButton = {
        let btn = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.setContentHuggingPriority(.required, for: .horizontal)
        return btn
    }()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        checkbox.target = self
        checkbox.action = #selector(handleToggle(_:))
        addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func configure(itemID: UUID, isChecked: Bool, isEnabled: Bool) {
        self.itemID = itemID
        checkbox.state = isChecked ? .on : .off
        checkbox.isEnabled = isEnabled
    }

    @objc private func handleToggle(_ sender: NSButton) {
        guard let itemID else { return }
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        onToggle?(itemID, sender.state == .on, shiftHeld)
    }
}

// MARK: - Name Cell

@MainActor
public final class NameCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueNameCell")

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .systemFont(ofSize: 13, weight: .regular)
        tf.lineBreakMode = .byTruncatingTail
        tf.maximumNumberOfLines = 1
        return tf
    }()

    private let cardBadge: NSImageView = {
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        iv.contentTintColor = CharlotteTheme.accent
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        iv.isHidden = true
        return iv
    }()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        let stack = NSStackView(views: [label, cardBadge])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func configure(item: QueueItem, localization: LocalizationStore) {
        label.stringValue = item.fileName
        let dimmed = (item.status == .done || item.status == .skipped)
        label.textColor = dimmed ? .secondaryLabelColor : .labelColor
        cardBadge.isHidden = !item.hasNameCard
        let badgeDescription = localization.gui("MAC_QUEUE_NAME_CARD_A11Y")
        cardBadge.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: badgeDescription)
        cardBadge.toolTip = badgeDescription
        toolTip = item.url.path
    }
}

// MARK: - Monospace Tabular Cell (Size & Version)

@MainActor
public final class MonospaceTextCellView: NSTableCellView {
    public static let sizeIdentifier = NSUserInterfaceItemIdentifier("QueueSizeCell")
    public static let versionIdentifier = NSUserInterfaceItemIdentifier("QueueVersionCell")

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        tf.textColor = .secondaryLabelColor
        tf.lineBreakMode = .byTruncatingTail
        tf.maximumNumberOfLines = 1
        return tf
    }()

    public init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.alignment = alignment
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func configure(text: String, toolTip: String? = nil) {
        label.stringValue = text
        self.toolTip = toolTip
    }
}

// MARK: - Key State Cell

@MainActor
public final class KeyCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueKeyCell")

    private var displayedItemID: UUID?
    private var lastState: QueueKeyState = .unknown

    private let iconView: NSImageView = {
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }()

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .systemFont(ofSize: 12, weight: .medium)
        tf.lineBreakMode = .byTruncatingTail
        return tf
    }()

    private let pillView: NSBox = {
        let box = NSBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.boxType = .custom
        box.borderType = .noBorder
        box.borderWidth = 0
        box.cornerRadius = 10
        box.fillColor = .clear
        box.contentViewMargins = .zero
        return box
    }()

    private var stackLeadingConstraint: NSLayoutConstraint?
    private var stackTrailingConstraint: NSLayoutConstraint?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        let stack = NSStackView(views: [iconView, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        pillView.contentView?.addSubview(stack)
        addSubview(pillView)
        if let pillContent = pillView.contentView {
            let leading = stack.leadingAnchor.constraint(equalTo: pillContent.leadingAnchor, constant: 0)
            let trailing = stack.trailingAnchor.constraint(equalTo: pillContent.trailingAnchor, constant: 0)
            stackLeadingConstraint = leading
            stackTrailingConstraint = trailing
            NSLayoutConstraint.activate([
                leading,
                trailing,
                stack.topAnchor.constraint(equalTo: pillContent.topAnchor, constant: 3),
                stack.bottomAnchor.constraint(equalTo: pillContent.bottomAnchor, constant: -3),
            ])
        }
        NSLayoutConstraint.activate([
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            pillView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            pillView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        displayedItemID = nil
        lastState = .unknown
        pillView.alphaValue = 1.0
    }

    public func configure(item: QueueItem, localization: LocalizationStore) {
        let sameItem = (displayedItemID == item.id)
        let transitionedToRecovered = sameItem && lastState != .recovered && item.keyState == .recovered
        displayedItemID = item.id
        lastState = item.keyState

        switch item.keyState {
        case .unknown:
            pillView.isHidden = true
            toolTip = nil
        case .present:
            pillView.isHidden = false
            pillView.fillColor = .clear
            stackLeadingConstraint?.constant = 0
            stackTrailingConstraint?.constant = 0
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.success
            label.stringValue = item.streamCipher ? "7.1+" : localization.gui("MAC_QUEUE_KEY_READY")
            label.textColor = .secondaryLabelColor
            toolTip = localization.gui("KEY_PRESENT_TIP")
        case .missing:
            pillView.isHidden = false
            pillView.fillColor = .clear
            stackLeadingConstraint?.constant = 0
            stackTrailingConstraint?.constant = 0
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "key.slash", accessibilityDescription: nil)
            iconView.contentTintColor = .tertiaryLabelColor
            label.stringValue = localization.gui("MAC_QUEUE_KEY_MISSING")
            label.textColor = .tertiaryLabelColor
            toolTip = localization.gui("KEY_MISSING_TIP")
        case .recovered:
            pillView.isHidden = false
            pillView.fillColor = CharlotteTheme.pillBackground(for: CharlotteTheme.accent)
            stackLeadingConstraint?.constant = 7
            stackTrailingConstraint?.constant = -7
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.accent
            label.stringValue = localization.gui("KEY_RECOVERED")
            label.textColor = CharlotteTheme.accent
            toolTip = localization.gui("KEY_RECOVERED")
            if transitionedToRecovered && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                pillView.alphaValue = 0.0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    pillView.animator().alphaValue = 1.0
                }
            } else {
                pillView.alphaValue = 1.0
            }
        }
    }
}

// MARK: - Subtitles Cell

@MainActor
public final class SubtitlesCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueSubtitlesCell")

    private let iconView: NSImageView = {
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }()

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        return tf
    }()

    private let stack: NSStackView

    public override init(frame frameRect: NSRect) {
        self.stack = NSStackView(views: [iconView, label])
        super.init(frame: frameRect)
        identifier = Self.identifier
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func configure(item: QueueItem, localization: LocalizationStore) {
        guard let subs = item.subtitles else {
            stack.isHidden = true
            toolTip = nil
            return
        }
        stack.isHidden = false
        if subs.isEmpty {
            iconView.image = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)
            iconView.contentTintColor = .tertiaryLabelColor
            label.stringValue = "0"
            label.textColor = .tertiaryLabelColor
            toolTip = localization.gui("NO_SUBTITLES_TIP")
        } else {
            iconView.image = NSImage(systemSymbolName: "captions.bubble.fill", accessibilityDescription: nil)
            iconView.contentTintColor = CharlotteTheme.success
            label.stringValue = String(subs.count)
            label.textColor = .secondaryLabelColor
            toolTip = localization.gui("CACHED_SUBTITLES_TIP", values: [
                "languages": subs.joined(separator: ", "),
            ])
        }
    }
}

// MARK: - Status Capsule Cell (Includes Amber `Not encoded` v3.0.2 Warning State)

@MainActor
public final class StatusCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueStatusCell")

    private let pillView: NSBox = {
        let box = NSBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.boxType = .custom
        box.borderType = .noBorder
        box.borderWidth = 0
        box.cornerRadius = 10
        box.fillColor = .clear
        box.contentViewMargins = .zero
        return box
    }()

    private let pulseDot: NSBox = {
        let box = NSBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.boxType = .custom
        box.borderType = .noBorder
        box.borderWidth = 0
        box.cornerRadius = 3
        box.fillColor = .clear
        box.contentViewMargins = .zero
        box.wantsLayer = true
        box.isHidden = true
        return box
    }()

    private let iconView: NSImageView = {
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        iv.setContentHuggingPriority(.required, for: .horizontal)
        iv.isHidden = true
        return iv
    }()

    private let label: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .systemFont(ofSize: 12, weight: .medium)
        tf.lineBreakMode = .byTruncatingTail
        return tf
    }()

    private var isPulsing = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        let stack = NSStackView(views: [pulseDot, iconView, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        pillView.contentView?.addSubview(stack)
        addSubview(pillView)
        if let pillContent = pillView.contentView {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: pillContent.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: pillContent.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: pillContent.topAnchor, constant: 3),
                stack.bottomAnchor.constraint(equalTo: pillContent.bottomAnchor, constant: -3),
            ])
        }
        NSLayoutConstraint.activate([
            pulseDot.widthAnchor.constraint(equalToConstant: 6),
            pulseDot.heightAnchor.constraint(equalToConstant: 6),
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            pillView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        stopPulse()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopPulse()
        }
    }

    public func configure(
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
            label.stringValue = Self.localizedStage(stage, localization: localization)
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
            // Upstream v3.0.2 distinct amber warning fallback status (output valid, encode failed).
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

    public static func localizedStage(_ stage: String?, localization: LocalizationStore) -> String {
        switch stage {
        case "demux": localization.gui("STAGE_DEMUX")
        case "crack": localization.gui("STAGE_CRACK")
        case "ffmpeg": localization.gui("STAGE_FFMPEG")
        case "subtitles": localization.gui("STAGE_SUBTITLES")
        case "download": localization.gui("STAGE_DOWNLOAD")
        default: localization.gui("STATUS_RUNNING")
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
        pulseDot.layer?.add(anim, forKey: "charlotte.pulse")
    }

    private func stopPulse() {
        guard isPulsing else { return }
        isPulsing = false
        pulseDot.layer?.removeAnimation(forKey: "charlotte.pulse")
    }
}

// MARK: - 120Hz Layer-Backed Progress Cell (Strict `displayedItemID` Recycle Guard)

@MainActor
public final class ProgressCellView: NSTableCellView {
    public static let identifier = NSUserInterfaceItemIdentifier("QueueProgressCell")

    private var displayedItemID: UUID?
    private var displayedFraction: Double = 0.0
    private var displayedStatus: JobStatus = .pending

    private let trackView: NSView = {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.cornerRadius = 3
        return view
    }()

    private let fillLayer: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = 3
        return layer
    }()

    private let percentLabel: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        tf.textColor = .secondaryLabelColor
        tf.alignment = .right
        tf.lineBreakMode = .byClipping
        tf.setContentCompressionResistancePriority(.required, for: .horizontal)
        tf.setContentHuggingPriority(.required, for: .horizontal)
        return tf
    }()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        trackView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trackView.layer?.addSublayer(fillLayer)
        addSubview(trackView)
        addSubview(percentLabel)

        NSLayoutConstraint.activate([
            trackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            trackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            trackView.heightAnchor.constraint(equalToConstant: 6),
            percentLabel.leadingAnchor.constraint(equalTo: trackView.trailingAnchor, constant: 8),
            percentLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            percentLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            percentLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        displayedItemID = nil
        displayedFraction = 0.0
        displayedStatus = .pending
        fillLayer.removeAllAnimations()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            fillLayer.backgroundColor = fillColor(for: displayedStatus).cgColor
        }
    }

    public override func layout() {
        super.layout()
        updateFillFrame(fraction: displayedFraction, animated: false)
    }

    public func configure(itemID: UUID, fraction: Double, status: JobStatus, hasProgress: Bool) {
        displayedStatus = status
        guard hasProgress else {
            trackView.isHidden = true
            percentLabel.isHidden = true
            displayedItemID = itemID
            displayedFraction = 0.0
            return
        }

        trackView.isHidden = false
        percentLabel.isHidden = false

        let clamped = min(max(fraction, 0.0), 1.0)
        let sameRow = (displayedItemID == itemID)
        let animateForward = sameRow
            && clamped > displayedFraction
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        displayedItemID = itemID
        displayedFraction = clamped

        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            fillLayer.backgroundColor = fillColor(for: status).cgColor
        }
        percentLabel.stringValue = "\(Int((clamped * 100.0).rounded()))%"
        updateFillFrame(fraction: clamped, animated: animateForward)
    }

    private func fillColor(for status: JobStatus) -> NSColor {
        switch status {
        case .done: CharlotteTheme.success
        case .notEncoded: CharlotteTheme.warning
        case .error: CharlotteTheme.error
        case .cancelled: CharlotteTheme.warning
        default: CharlotteTheme.accent
        }
    }

    private func updateFillFrame(fraction: Double, animated: Bool) {
        let bounds = trackView.bounds
        let targetWidth = max(0, bounds.width * CGFloat(fraction))
        let targetFrame = CGRect(x: 0, y: 0, width: targetWidth, height: bounds.height)

        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            fillLayer.frame = targetFrame
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillLayer.removeAllAnimations()
            fillLayer.frame = targetFrame
            CATransaction.commit()
        }
    }
}
