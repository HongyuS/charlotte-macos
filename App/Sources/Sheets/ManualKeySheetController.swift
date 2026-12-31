// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteResources
import Foundation

/// Pure validation logic for manual key entry (strict ASCII decimal & strict ASCII hex — never `Character.isHexDigit`).
public enum ManualKeyValidator {
    /// Validates a pre-7.1 unsigned decimal `videoKey` and returns the trimmed normalized string, or `nil`.
    public static func validateLegacyVideoKey(_ raw: String) -> String? {
        guard let value = KeysCatalog.parseStrictASCIIDecimal(raw) else {
            return nil
        }
        return String(value)
    }

    /// Validates a 7.1+ stream-cipher pair (`audioKey` < 2^56, 32-char strict ASCII hex `aesKey`)
    /// and returns `"<audioKey>:<lowercaseHex>"`, or `nil`.
    public static func validateStreamKey(audioKey rawAudio: String, aesKey rawAES: String) -> String? {
        guard let audio = KeysCatalog.parseStrictASCIIDecimal(rawAudio),
              audio <= KeysCatalog.keyMask,
              let aesBytes = KeysCatalog.parseStrictASCIIAESKey(rawAES) else {
            return nil
        }
        let hex = aesBytes.map { String(format: "%02x", $0) }.joined()
        return "\(audio):\(hex)"
    }
}

/// Adaptive sheet for entering a pre-7.1 decimal `videoKey` or 7.1+ `audioKey` + 32-char ASCII hex `aesKey`.
@MainActor
public final class ManualKeySheetController: NSWindowController, NSTextFieldDelegate {
    private let item: QueueItem
    private let localization: LocalizationStore
    private let onComplete: (_ validatedKey: String?) -> Void

    private let videoKeyField = NSTextField()
    private let audioKeyField = NSTextField()
    private let aesKeyField = NSTextField()
    private let validationLabel = NSTextField(labelWithString: "")
    private let startButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private var didDismiss = false

    public init(
        item: QueueItem,
        localization: LocalizationStore,
        onComplete: @escaping (_ validatedKey: String?) -> Void
    ) {
        self.item = item
        self.localization = localization
        self.onComplete = onComplete

        let height: CGFloat = item.streamCipher ? 270 : 210
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = localization.gui("SET_KEY_TITLE")
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        buildUI(in: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present(asSheetOn parentWindow: NSWindow) {
        guard let sheet = window else { return }
        parentWindow.beginSheet(sheet) { [weak self] _ in
            _ = self
        }
        if item.streamCipher {
            sheet.makeFirstResponder(audioKeyField)
        } else {
            sheet.makeFirstResponder(videoKeyField)
        }
    }

    private func buildUI(in panel: NSPanel) {
        let loc = localization
        let root = NSView(frame: panel.contentLayoutRect)
        root.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = root

        let title = NSTextField(labelWithString: loc.gui(item.streamCipher ? "DECRYPTION_KEYS" : "DECRYPTION_KEY"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let caption = NSTextField(wrappingLabelWithString: loc.gui("SET_KEY_CAPTION", values: ["file": item.fileName]))
        caption.font = .systemFont(ofSize: 12)
        caption.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [title, caption])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10

        if item.streamCipher {
            configureCodeField(audioKeyField, placeholder: "6542161829131848")
            configureCodeField(aesKeyField, placeholder: "f9e9e1c5cf3a68deffa0a4d3df665836")

            let audioLabel = makeFieldLabel(loc.gui("AUDIO_KEY"))
            let audioHint = makeHintLabel(loc.gui("DECIMAL_KEY_FORMAT"))
            let aesLabel = makeFieldLabel(loc.gui("AES_KEY"))
            let aesHint = makeHintLabel(loc.gui("HEX_KEY_FORMAT"))

            stack.addArrangedSubview(audioLabel)
            stack.addArrangedSubview(audioKeyField)
            stack.addArrangedSubview(audioHint)
            stack.addArrangedSubview(aesLabel)
            stack.addArrangedSubview(aesKeyField)
            stack.addArrangedSubview(aesHint)

            NSLayoutConstraint.activate([
                audioKeyField.widthAnchor.constraint(equalTo: stack.widthAnchor),
                aesKeyField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        } else {
            configureCodeField(videoKeyField, placeholder: "6542161829131848")
            let videoLabel = makeFieldLabel(loc.gui("VIDEO_KEY"))
            let videoHint = makeHintLabel(loc.gui("DECIMAL_KEY_FORMAT"))

            stack.addArrangedSubview(videoLabel)
            stack.addArrangedSubview(videoKeyField)
            stack.addArrangedSubview(videoHint)

            NSLayoutConstraint.activate([
                videoKeyField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }

        validationLabel.font = .systemFont(ofSize: 11.5)
        validationLabel.textColor = CharlotteTheme.error
        validationLabel.stringValue = ""
        stack.addArrangedSubview(validationLabel)

        cancelButton.title = loc.gui("CANCEL")
        cancelButton.bezelStyle = .push
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed(_:))

        startButton.title = loc.gui("START")
        startButton.bezelStyle = .push
        startButton.tintProminence = .primary
        startButton.keyEquivalent = "\r"
        startButton.target = self
        startButton.action = #selector(startPressed(_:))
        startButton.isEnabled = false

        let buttonRow = NSStackView(views: [NSView(), cancelButton, startButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        stack.addArrangedSubview(buttonRow)

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        revalidate()
    }

    private func configureCodeField(_ field: NSTextField, placeholder: String) {
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        field.placeholderString = placeholder
        field.isAutomaticTextCompletionEnabled = false
        field.delegate = self
    }

    private func makeFieldLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 12, weight: .medium)
        return lbl
    }

    private func makeHintLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(wrappingLabelWithString: text)
        lbl.font = .systemFont(ofSize: 11)
        lbl.textColor = .tertiaryLabelColor
        return lbl
    }

    private func validatedKey() -> String? {
        if item.streamCipher {
            return ManualKeyValidator.validateStreamKey(
                audioKey: audioKeyField.stringValue,
                aesKey: aesKeyField.stringValue
            )
        }
        return ManualKeyValidator.validateLegacyVideoKey(videoKeyField.stringValue)
    }

    private func revalidate() {
        let key = validatedKey()
        startButton.isEnabled = (key != nil)
        let anyTyped = item.streamCipher
            ? (!audioKeyField.stringValue.isEmpty || !aesKeyField.stringValue.isEmpty)
            : !videoKeyField.stringValue.isEmpty
        if anyTyped && key == nil {
            validationLabel.stringValue = item.streamCipher
                ? "Audio key must be a 56-bit ASCII decimal integer and AES key must be 32 ASCII hex characters."
                : "Video key must be an unsigned ASCII decimal integer."
        } else {
            validationLabel.stringValue = ""
        }
    }

    public func controlTextDidChange(_ obj: Notification) {
        revalidate()
    }

    @objc private func cancelPressed(_ sender: Any?) {
        dismiss(with: nil)
    }

    @objc private func startPressed(_ sender: Any?) {
        guard let key = validatedKey() else { return }
        dismiss(with: key)
    }

    public func dismiss(with key: String?) {
        guard !didDismiss else { return }
        didDismiss = true
        guard let sheet = window else {
            onComplete(key)
            return
        }
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.close()
        }
        onComplete(key)
    }
}
