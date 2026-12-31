import Foundation

/// Bit-exact Swift port of upstream `stages/ass.py` converting Genshin Impact `.srt` subtitles
/// into official Advanced SubStation Alpha v4+ (`.ass`) scripts.
public struct ASSConverter: Sendable {
    /// Upstream truncation fixes where trailing cues from another cutscene were appended past video end.
    public static let videoEndFixes: [String: String] = [
        "Cs_Natlan_AQ50120901_MVBT_VI": "00:01:06,53",
    ]

    /// Per-line ASS override tags matching official Genshin Impact cutscene rendering.
    public static let overrideTags = #"{\blur1.2\xbord0.0666667}"#

    private static let timingRegex = try! NSRegularExpression(pattern: #"[0-9]{2}:[0-9]{2}:[0-9]{2},[0-9]{2}"#)
    private static let blockSeparatorRegex = try! NSRegularExpression(pattern: #"\n{2,}"#)
    private static let openStyleTagRegex = try! NSRegularExpression(pattern: #"<([ubi])>"#)
    private static let closeStyleTagRegex = try! NSRegularExpression(pattern: #"</([ubi])>"#)
    private static let fontColorRegex = try! NSRegularExpression(
        pattern: #"<font\s+color="?#([0-9A-Za-z_]{2})([0-9A-Za-z_]{2})([0-9A-Za-z_]{2})"?>"#
    )
    private static let closeFontRegex = try! NSRegularExpression(pattern: #"</font>"#)

    public let fontName: String
    public let dialogLines: [String]

    /// Parses raw SRT text into ASS `Dialogue:` lines with exact upstream semantics.
    public init(srtContent: String, stem: String, language: SubtitleLanguage) {
        self.init(srtContent: srtContent, stem: stem, languageCode: language.rawValue)
    }

    /// Parses raw SRT text using a raw language code (e.g. `"EN"`, `"JP"`, `"VI"`).
    public init(srtContent: String, stem: String, languageCode: String) {
        self.fontName = FontManager.gameFont(forLanguageCode: languageCode).expectedFamilyName
        self.dialogLines = Self.parseDialogLines(srtContent: srtContent, stem: stem)
    }

    /// Loads and parses an `.srt` file from disk (handling UTF-8 BOM automatically).
    public init(srtURL: URL, language: SubtitleLanguage) throws {
        try self.init(srtURL: srtURL, languageCode: language.rawValue)
    }

    /// Loads and parses an `.srt` file from disk using a raw language code.
    public init(srtURL: URL, languageCode: String) throws {
        let data = try Data(contentsOf: srtURL)
        let text = Self.decodeUTF8StrippingBOM(data)
        let stem = srtURL.deletingPathExtension().lastPathComponent
        self.init(srtContent: text, stem: stem, languageCode: languageCode)
    }

    public var hasDialog: Bool {
        !dialogLines.isEmpty
    }

    /// Renders the complete ASS v4+ script matching upstream `stages/ass.py` bit-for-bit.
    public func renderASS() -> String {
        let styleLine = [
            "Style: Default",
            fontName,
            "10.9",
            "&H00FFFFFF",
            "&H000000FF",
            "&H40303030",
            "&H00484848",
            "0",
            "0",
            "0",
            "0",
            "100.0",
            "100.0",
            "0.0",
            "0.0",
            "1",
            "0.05",
            "0",
            "2",
            "13",
            "13",
            "17",
            "1",
        ].joined(separator: ",")

        let header = [
            "[Script Info]",
            "; This is an Advanced Sub Station Alpha v4+ script.",
            "ScriptType: v4.00+",
            "Collisions: Normal",
            "WrapStyle: 1",
            "ScaledBorderAndShadow: yes",
            "PlayDepth: 0",
            "PlayResX: 512",
            "PlayResY: 288",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, "
                + "OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, "
                + "ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, "
                + "MarginL, MarginR, MarginV, Encoding",
            styleLine,
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Actor, MarginL, MarginR, MarginV, Effect, Text",
        ].joined(separator: "\n")

        if dialogLines.isEmpty {
            return header
        }
        return ([header] + dialogLines).joined(separator: "\n")
    }

    /// Converts and atomically writes `<stem>.ass` inside `outputDirectory`.
    ///
    /// Returns the written `.ass` URL, or `nil` if the SRT file contained no valid cues.
    @discardableResult
    public static func convertFile(
        srtURL: URL,
        language: SubtitleLanguage,
        outputDirectory: URL
    ) throws -> URL? {
        try convertFile(srtURL: srtURL, languageCode: language.rawValue, outputDirectory: outputDirectory)
    }

    /// Converts and atomically writes `<stem>.ass` inside `outputDirectory` using a raw language code.
    @discardableResult
    public static func convertFile(
        srtURL: URL,
        languageCode: String,
        outputDirectory: URL
    ) throws -> URL? {
        let converter = try ASSConverter(srtURL: srtURL, languageCode: languageCode)
        guard converter.hasDialog else {
            return nil
        }
        let stem = srtURL.deletingPathExtension().lastPathComponent
        let outputURL = outputDirectory.appendingPathComponent("\(stem).ass", isDirectory: false)
        try CharlotteFileOps.writeAtomically(Data(converter.renderASS().utf8), to: outputURL)
        return outputURL
    }

    // MARK: - Private Parser Helpers

    private static func decodeUTF8StrippingBOM(_ data: Data) -> String {
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.index(after: data.startIndex)] == 0xBB,
           data[data.index(data.startIndex, offsetBy: 2)] == 0xBF
        {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseDialogLines(srtContent: String, stem: String) -> [String] {
        var text = srtContent
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        let normalized = normalizeLineEndings(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        let videoEnd = videoEndFixes[stem]
        let blocks = splitBlocks(normalized)

        var linesOut: [String] = []
        linesOut.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count >= 3 else { continue }

            let indexText = lines[0].trimmingCharacters(in: .whitespaces)
            guard isAllDigits(indexText) else { continue }

            let timings = extractTimings(from: lines[1])
            guard timings.count == 2 else { continue }

            if let videoEnd, timings[0] >= videoEnd {
                continue
            }

            let start = formatTiming(timings[0])
            let end = formatTiming(timings[1])

            // Hard break (\N) because libass renders soft \n as space unless WrapStyle == 2.
            let joined = lines[2...]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: #"\N"#)
            let translated = translateHTMLTags(joined)

            linesOut.append("Dialogue: 0,\(start),\(end),Default,,0,0,0,,\(overrideTags)\(translated)")
        }

        return linesOut
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        // Matches Python's "\n".join(content.splitlines()).
        var lines: [String] = []
        var current = ""
        var i = text.startIndex
        while i < text.endIndex {
            let scalar = text.unicodeScalars[i]
            if scalar == "\r" {
                lines.append(current)
                current = ""
                let next = text.unicodeScalars.index(after: i)
                if next < text.unicodeScalars.endIndex && text.unicodeScalars[next] == "\n" {
                    i = text.unicodeScalars.index(after: next)
                } else {
                    i = next
                }
                continue
            }
            if scalar == "\n" || scalar == "\u{000B}" || scalar == "\u{000C}"
                || scalar == "\u{001C}" || scalar == "\u{001D}" || scalar == "\u{001E}"
                || scalar == "\u{0085}" || scalar == "\u{2028}" || scalar == "\u{2029}"
            {
                lines.append(current)
                current = ""
                i = text.unicodeScalars.index(after: i)
                continue
            }
            current.unicodeScalars.append(scalar)
            i = text.unicodeScalars.index(after: i)
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines.joined(separator: "\n")
    }

    private static func splitBlocks(_ normalized: String) -> [String] {
        let ns = normalized as NSString
        let matches = blockSeparatorRegex.matches(
            in: normalized,
            range: NSRange(location: 0, length: ns.length)
        )
        if matches.isEmpty {
            return [normalized]
        }
        var blocks: [String] = []
        var cursor = 0
        for match in matches {
            blocks.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            cursor = match.range.location + match.range.length
        }
        if cursor <= ns.length {
            blocks.append(ns.substring(from: cursor))
        }
        return blocks
    }

    private static func isAllDigits(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    private static func extractTimings(from line: String) -> [String] {
        let ns = line as NSString
        let matches = timingRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
        return matches.map { ns.substring(with: $0.range) }
    }

    private static func formatTiming(_ timing: String) -> String {
        let dotted = timing.replacingOccurrences(of: ",", with: ".")
        if dotted.hasPrefix("0") {
            return String(dotted.dropFirst())
        }
        return dotted
    }

    private static func translateHTMLTags(_ input: String) -> String {
        var result = input

        // 1. <b> -> {\b1}, <i> -> {\i1}, <u> -> {\u1}
        result = openStyleTagRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: #"{\\$11}"#
        )
        // 2. </b> -> {\b0}, </i> -> {\i0}, </u> -> {\u0}
        result = closeStyleTagRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: #"{\\$10}"#
        )
        // 3. <font color="#RRGGBB"> -> {\c&HBBGGRR&}
        result = fontColorRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: #"{\\c&H$3$2$1&}"#
        )
        // 4. </font> -> ""
        result = closeFontRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: (result as NSString).length),
            withTemplate: ""
        )

        return result
    }
}
