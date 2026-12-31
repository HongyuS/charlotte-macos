// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CharlotteEngine
import CharlotteResources
import Foundation

/// Release item decoded from the GitHub Releases API.
public struct GitHubRelease: Decodable, Sendable, Equatable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: String
    public let draft: Bool
    public let publishedAt: String?

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case publishedAt = "published_at"
    }
}

/// Safe pure-AppKit Markdown renderer for Release History notes.
///
/// Validates EVERY link strictly against `http` / `https` schemes so malicious or local
/// `file://`, `javascript:`, or custom-scheme links in remote release notes are never made clickable.
public enum ReleaseNotesFormatter {
    private static let linkRegex = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#)
    private static let boldRegex = try! NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#)
    private static let codeRegex = try! NSRegularExpression(pattern: #"`([^`]+)`"#)
    private static let semverTagRegex = try! NSRegularExpression(pattern: #"^v?(\d+(?:\.\d+){1,3})$"#)

    /// Returns `true` iff `urlString` parses as a valid `http://` or `https://` URL with a non-empty host.
    public static func sanitizedExternalURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Filters non-draft releases matching semver tag format and sorts newest-first.
    public static func filterAndSort(_ releases: [GitHubRelease]) -> [GitHubRelease] {
        releases.filter { rel in
            guard !rel.draft else { return false }
            let ns = rel.tagName as NSString
            let range = NSRange(location: 0, length: ns.length)
            return semverTagRegex.firstMatch(in: rel.tagName, range: range) != nil
        }.sorted { lhs, rhs in
            CharlotteFormatters.compareVersions(lhs.tagName, rhs.tagName) == .orderedDescending
        }
    }

    /// Formats a list of GitHub releases into an adaptive Light/Dark `NSAttributedString` for `NSTextView`.
    @MainActor
    public static func format(releases: [GitHubRelease]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, release) in releases.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n\n", attributes: bodyAttrs()))
            }

            let title = (release.name?.isEmpty == false ? release.name! : release.tagName)
            var headerAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 16, weight: .bold),
                .foregroundColor: NSColor.labelColor,
            ]
            if let safeURL = sanitizedExternalURL(from: release.htmlURL) {
                headerAttrs[.link] = safeURL
            }
            result.append(NSAttributedString(string: title, attributes: headerAttrs))

            if let date = release.publishedAt?.prefix(10) {
                result.append(NSAttributedString(
                    string: "  (\(date))\n",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ]
                ))
            } else {
                result.append(NSAttributedString(string: "\n", attributes: bodyAttrs()))
            }

            let markdown = release.body ?? ""
            result.append(renderMarkdown(markdown))
        }
        return result
    }

    @MainActor
    public static func renderMarkdown(_ markdown: String) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var inCodeFence = false
        for (idx, rawLine) in lines.enumerated() {
            if idx > 0 {
                output.append(NSAttributedString(string: "\n", attributes: bodyAttrs()))
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
                continue
            }
            if inCodeFence {
                output.append(NSAttributedString(
                    string: rawLine,
                    attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.35),
                    ]
                ))
                continue
            }

            if trimmed.hasPrefix("### ") {
                output.append(NSAttributedString(
                    string: String(trimmed.dropFirst(4)),
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
                        .foregroundColor: NSColor.labelColor,
                    ]
                ))
            } else if trimmed.hasPrefix("## ") {
                output.append(NSAttributedString(
                    string: String(trimmed.dropFirst(3)),
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 14.5, weight: .semibold),
                        .foregroundColor: NSColor.labelColor,
                    ]
                ))
            } else if trimmed.hasPrefix("# ") {
                output.append(NSAttributedString(
                    string: String(trimmed.dropFirst(2)),
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 15.5, weight: .bold),
                        .foregroundColor: NSColor.labelColor,
                    ]
                ))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                let bullet = NSMutableAttributedString(string: "• ", attributes: bodyAttrs())
                bullet.append(renderInline(String(trimmed.dropFirst(2))))
                output.append(bullet)
            } else {
                output.append(renderInline(rawLine))
            }
        }
        return output
    }

    @MainActor
    private static func renderInline(_ text: String) -> NSAttributedString {
        let mutable = NSMutableAttributedString(string: text, attributes: bodyAttrs())

        // 1. Markdown links [label](url) — strictly sanitized to http/https only!
        let linkMatches = linkRegex.matches(
            in: mutable.string,
            range: NSRange(location: 0, length: mutable.length)
        ).reversed()
        for match in linkMatches {
            let ns = mutable.string as NSString
            let label = ns.substring(with: match.range(at: 1))
            let target = ns.substring(with: match.range(at: 2))
            var attrs = bodyAttrs()
            if let safeURL = sanitizedExternalURL(from: target) {
                attrs[.link] = safeURL
                attrs[.foregroundColor] = CharlotteTheme.accent
            }
            mutable.replaceCharacters(in: match.range, with: NSAttributedString(string: label, attributes: attrs))
        }

        // 2. Inline code `code`
        let codeMatches = codeRegex.matches(
            in: mutable.string,
            range: NSRange(location: 0, length: mutable.length)
        ).reversed()
        for match in codeMatches {
            let ns = mutable.string as NSString
            let content = ns.substring(with: match.range(at: 1))
            mutable.replaceCharacters(
                in: match.range,
                with: NSAttributedString(
                    string: content,
                    attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                        .foregroundColor: NSColor.labelColor,
                        .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.35),
                    ]
                )
            )
        }

        // 3. Bold **text**
        let boldMatches = boldRegex.matches(
            in: mutable.string,
            range: NSRange(location: 0, length: mutable.length)
        ).reversed()
        for match in boldMatches {
            let ns = mutable.string as NSString
            let content = ns.substring(with: match.range(at: 1))
            mutable.replaceCharacters(
                in: match.range,
                with: NSAttributedString(
                    string: content,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                        .foregroundColor: NSColor.labelColor,
                    ]
                )
            )
        }

        return mutable
    }

    @MainActor
    private static func bodyAttrs() -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]
    }
}

/// Modeless Release History window rendering GitHub release notes in a native `NSTextView`.
@MainActor
public final class ReleaseHistoryWindowController: NSWindowController, NSTextViewDelegate {
    private static let releasesEndpoint = URL(
        string: "https://api.github.com/repos/The-Steambird/charlotte/releases?per_page=20"
    )!

    private let localization: LocalizationStore
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private var fetchTask: Task<Void, Never>?

    public init(localization: LocalizationStore) {
        self.localization = localization
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = localization.gui("RELEASE_HISTORY")
        window.minSize = NSSize(width: 520, height: 380)
        window.setFrameAutosaveName("CharlotteReleaseHistory")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func presentAndRefresh() {
        window?.title = localization.gui("RELEASE_HISTORY")
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        loadReleases()
    }

    private func buildUI(in window: NSWindow) {
        let root = NSView(frame: window.contentLayoutRect)
        root.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = root

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.writingToolsBehavior = .none
        textView.textContainerInset = NSSize(width: 20, height: 18)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self

        scrollView.documentView = textView
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }

    private func loadReleases() {
        fetchTask?.cancel()
        setText(NSAttributedString(
            string: localization.gui("RELEASE_HISTORY_LOADING"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        ))

        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var req = URLRequest(url: Self.releasesEndpoint, timeoutInterval: 15)
                req.setValue("charlotte-macos/\(CharlotteVersion.current)", forHTTPHeaderField: "User-Agent")
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                let decoded = try JSONDecoder().decode([GitHubRelease].self, from: data)
                let sorted = ReleaseNotesFormatter.filterAndSort(decoded)
                self.setText(ReleaseNotesFormatter.format(releases: sorted))
            } catch is CancellationError {
                return
            } catch {
                let message = self.localization.gui("RELEASE_HISTORY_FAILED", values: [
                    "reason": error.localizedDescription,
                ])
                self.setText(NSAttributedString(
                    string: message,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13),
                        .foregroundColor: CharlotteTheme.error,
                    ]
                ))
            }
        }
    }

    private func setText(_ attributed: NSAttributedString) {
        textView.textStorage?.setAttributedString(attributed)
    }

    // Strict http/https-only link click guard.
    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let raw: String
        if let url = link as? URL {
            raw = url.absoluteString
        } else if let str = link as? String {
            raw = str
        } else {
            return true
        }
        if let safeURL = ReleaseNotesFormatter.sanitizedExternalURL(from: raw) {
            NSWorkspace.shared.open(safeURL)
        }
        return true
    }
}
