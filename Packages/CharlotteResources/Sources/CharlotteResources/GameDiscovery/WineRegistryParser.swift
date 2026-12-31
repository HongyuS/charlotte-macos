import Foundation

/// Read-only parser for Wine `user.reg` registry files and `<prefix>/dosdevices/<drive>:` symlinks.
public enum WineRegistryParser: Sendable {
    /// Target registry section paths checked for Genshin Impact installations.
    public struct RegistryInstallMatch: Sendable, Equatable, Hashable {
        public let region: GameRegion
        public let windowsPath: String
        public let sectionPath: String

        public init(region: GameRegion, windowsPath: String, sectionPath: String) {
            self.region = region
            self.windowsPath = windowsPath
            self.sectionPath = sectionPath
        }
    }

    private static let globalSectionPaths: [String] = [
        #"software\cognosphere\hyp\1_0\hk4e_global"#,
        #"software\mihoyo\hyp\1_0\hk4e_global"#,
    ]

    private static let cnSectionPaths: [String] = [
        #"software\mihoyo\hyp\1_1\hk4e_cn"#,
        #"software\cognosphere\hyp\1_1\hk4e_cn"#,
    ]

    /// Parses a Wine `user.reg` file read-only and extracts all Genshin Impact `GameInstallPath`
    /// entries for Global and CN regions.
    public static func parseGenshinInstallPaths(fromFileAt url: URL) -> [RegistryInstallMatch] {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else {
            return []
        }
        return parseGenshinInstallPaths(from: content)
    }

    /// Parses raw Wine `user.reg` text in strictly O(N) linear time and extracts Global and CN
    /// `GameInstallPath` values.
    public static func parseGenshinInstallPaths(from content: String) -> [RegistryInstallMatch] {
        var currentSection: String?
        var currentRegion: GameRegion?
        var results: [RegistryInstallMatch] = []

        var pendingHexLine = ""
        var inHexContinuation = false

        func flushPendingHexLine() {
            guard !pendingHexLine.isEmpty, let section = currentSection, let region = currentRegion else {
                pendingHexLine = ""
                inHexContinuation = false
                return
            }
            if let (keyName, value) = parseKeyValueLine(pendingHexLine),
               keyName.caseInsensitiveCompare("GameInstallPath") == .orderedSame,
               !value.isEmpty
            {
                results.append(
                    RegistryInstallMatch(
                        region: region,
                        windowsPath: value,
                        sectionPath: section
                    )
                )
            }
            pendingHexLine = ""
            inHexContinuation = false
        }

        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let lineSlice = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
            let trimmed = trimLeadingWhitespace(lineSlice)
            if trimmed.isEmpty {
                if inHexContinuation {
                    flushPendingHexLine()
                }
                continue
            }

            if trimmed.first == "[" {
                if inHexContinuation {
                    flushPendingHexLine()
                }
                if let closeIdx = trimmed.firstIndex(of: "]") {
                    let rawSection = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
                    let normalized = unescapeSectionPath(rawSection).lowercased()
                    currentSection = normalized
                    currentRegion = region(forNormalizedSection: normalized)
                } else {
                    currentSection = nil
                    currentRegion = nil
                }
                continue
            }

            // Skip every non-Genshin section in O(1) without allocating or joining giant hex blobs.
            guard let section = currentSection, let region = currentRegion else {
                continue
            }

            if inHexContinuation {
                let continues = trimmed.last == "\\"
                let chunk = continues ? trimmed.dropLast() : trimmed
                pendingHexLine.append(contentsOf: chunk)
                if !continues {
                    flushPendingHexLine()
                }
                continue
            }

            let first = trimmed.first
            if first == ";" || first == "#" {
                continue
            }

            // Only examine lines starting with `"GameInstallPath"` (case-insensitive) inside matching sections.
            guard first == "\"" else { continue }
            let lineStr = String(trimmed)
            if lineStr.hasSuffix("\\") && lineStr.contains("=hex(") {
                pendingHexLine = String(lineStr.dropLast())
                inHexContinuation = true
                continue
            }

            if let (keyName, value) = parseKeyValueLine(lineStr),
               keyName.caseInsensitiveCompare("GameInstallPath") == .orderedSame,
               !value.isEmpty
            {
                results.append(
                    RegistryInstallMatch(
                        region: region,
                        windowsPath: value,
                        sectionPath: section
                    )
                )
            }
        }

        if inHexContinuation {
            flushPendingHexLine()
        }

        return results
    }

    private static func trimLeadingWhitespace(_ slice: Substring) -> Substring {
        var s = slice
        while let first = s.first, first == " " || first == "\t" {
            s = s.dropFirst()
        }
        while let last = s.last, last == " " || last == "\t" {
            s = s.dropLast()
        }
        return s
    }

    /// Decodes a Wine `user.reg` escaped string literal (without outer quotes), handling
    /// `\\`, `\"`, C-style escapes, and `\xXXXX` UTF-16 hex escape sequences (including surrogate pairs).
    public static func unescapeRegistryString(_ raw: String) -> String {
        var utf16Units: [UInt16] = []
        utf16Units.reserveCapacity(raw.utf16.count)

        var idx = raw.startIndex
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch != "\\" {
                for unit in String(ch).utf16 {
                    utf16Units.append(unit)
                }
                idx = raw.index(after: idx)
                continue
            }

            let next = raw.index(after: idx)
            guard next < raw.endIndex else {
                utf16Units.append(UInt16(0x5C))
                break
            }

            let esc = raw[next]
            switch esc {
            case "\\":
                utf16Units.append(UInt16(0x5C))
                idx = raw.index(after: next)
            case "\"":
                utf16Units.append(UInt16(0x22))
                idx = raw.index(after: next)
            case "n":
                utf16Units.append(UInt16(0x0A))
                idx = raw.index(after: next)
            case "r":
                utf16Units.append(UInt16(0x0D))
                idx = raw.index(after: next)
            case "t":
                utf16Units.append(UInt16(0x09))
                idx = raw.index(after: next)
            case "a":
                utf16Units.append(UInt16(0x07))
                idx = raw.index(after: next)
            case "b":
                utf16Units.append(UInt16(0x08))
                idx = raw.index(after: next)
            case "e":
                utf16Units.append(UInt16(0x1B))
                idx = raw.index(after: next)
            case "f":
                utf16Units.append(UInt16(0x0C))
                idx = raw.index(after: next)
            case "v":
                utf16Units.append(UInt16(0x0B))
                idx = raw.index(after: next)
            case "x":
                // Wine encodes non-ASCII UTF-16 code units as \xXXXX (1 to 4 ASCII hex digits).
                var hexCursor = raw.index(after: next)
                var value: UInt16 = 0
                var digits = 0
                while digits < 4, hexCursor < raw.endIndex,
                      let nibble = asciiHexValue(raw[hexCursor])
                {
                    value = (value << 4) | UInt16(nibble)
                    digits += 1
                    hexCursor = raw.index(after: hexCursor)
                }
                if digits > 0 {
                    utf16Units.append(value)
                    idx = hexCursor
                } else {
                    utf16Units.append(UInt16(0x78))
                    idx = raw.index(after: next)
                }
            default:
                for unit in String(esc).utf16 {
                    utf16Units.append(unit)
                }
                idx = raw.index(after: next)
            }
        }

        return String(decoding: utf16Units, as: UTF16.self)
    }

    /// Resolves a Windows path (e.g. `G:\Genshin Impact\CN_Game`) against a Wine prefix's
    /// `<prefix>/dosdevices/<drive>:` symlink mapping.
    ///
    /// Strictly resolves single-colon `<drive>:` links (ignoring double-colon `<drive>::` raw disk
    /// entries). Falls back to `<prefix>/drive_c` for `C:` and `/` for `Z:` only when the
    /// `dosdevices` link is absent.
    public static func resolveWindowsPath(_ windowsPath: String, inWinePrefix prefixURL: URL) -> URL? {
        let trimmed = windowsPath.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
        guard !trimmed.isEmpty else { return nil }

        // Already a POSIX path (e.g. from a launcher argument).
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }

        let chars = Array(trimmed)
        guard chars.count >= 2,
              let driveLetter = asciiLowercaseLetter(chars[0]),
              chars[1] == ":"
        else {
            return nil
        }

        let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: 2)
        if remainderStart < trimmed.endIndex {
            let sep = trimmed[remainderStart]
            guard sep == "\\" || sep == "/" else { return nil }
        }

        let driveRoot = resolveDriveRoot(driveLetter: driveLetter, prefixURL: prefixURL)
        guard let root = driveRoot else { return nil }

        let remainder = String(trimmed[remainderStart...])
        let components = remainder
            .split(whereSeparator: { $0 == "\\" || $0 == "/" })
            .map(String.init)

        // Windows/Wine clamps `..` at the drive root so `C:\..\..\etc\passwd` never escapes `<root>`.
        var stack: [String] = []
        stack.reserveCapacity(components.count)
        for component in components {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(component)
            }
        }

        var resolved = root
        for component in stack {
            resolved.appendPathComponent(component)
        }

        return resolved.standardizedFileURL
    }

    // MARK: - Private Helpers

    private static func resolveDriveRoot(driveLetter: Character, prefixURL: URL) -> URL? {
        let fm = FileManager.default
        let dosDevicesDir = prefixURL.appendingPathComponent("dosdevices", isDirectory: true)
        // Single-colon drive symlink ONLY (never double-colon raw device entries like "d::").
        let driveLink = dosDevicesDir.appendingPathComponent("\(driveLetter):", isDirectory: false)

        if let destination = try? fm.destinationOfSymbolicLink(atPath: driveLink.path) {
            let targetURL: URL
            if destination.hasPrefix("/") {
                targetURL = URL(fileURLWithPath: destination)
            } else {
                targetURL = dosDevicesDir.appendingPathComponent(destination)
            }
            return targetURL.resolvingSymlinksInPath().standardizedFileURL
        }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: driveLink.path, isDirectory: &isDir), isDir.boolValue {
            return driveLink.resolvingSymlinksInPath().standardizedFileURL
        }

        // Fallback only when dosdevices/<drive>: is not populated.
        if driveLetter == "c" {
            let driveC = prefixURL.appendingPathComponent("drive_c", isDirectory: true)
            if fm.fileExists(atPath: driveC.path, isDirectory: &isDir), isDir.boolValue {
                return driveC.resolvingSymlinksInPath().standardizedFileURL
            }
        } else if driveLetter == "z" {
            return URL(fileURLWithPath: "/", isDirectory: true)
        }

        return nil
    }

    private static func region(forNormalizedSection section: String) -> GameRegion? {
        if globalSectionPaths.contains(section) {
            return .global
        }
        if cnSectionPaths.contains(section) {
            return .cn
        }
        return nil
    }

    private static func unescapeSectionPath(_ raw: String) -> String {
        // Wine writes section separators as double backslashes: [Software\\miHoYo\\HYP\\1_1\\hk4e_cn]
        raw.replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func parseKeyValueLine(_ line: String) -> (String, String)? {
        guard line.hasPrefix("\"") else { return nil }
        guard let (keyRaw, afterKey) = extractQuotedLiteral(from: line, startingAt: line.startIndex) else {
            return nil
        }
        var cursor = afterKey
        while cursor < line.endIndex && (line[cursor] == " " || line[cursor] == "\t") {
            cursor = line.index(after: cursor)
        }
        guard cursor < line.endIndex, line[cursor] == "=" else {
            return nil
        }
        cursor = line.index(after: cursor)
        while cursor < line.endIndex && (line[cursor] == " " || line[cursor] == "\t") {
            cursor = line.index(after: cursor)
        }
        guard cursor < line.endIndex else { return nil }

        let key = unescapeRegistryString(keyRaw)
        let valueSlice = line[cursor...]

        if valueSlice.hasPrefix("\"") {
            guard let (valRaw, _) = extractQuotedLiteral(from: line, startingAt: cursor) else {
                return nil
            }
            return (key, unescapeRegistryString(valRaw))
        }

        // Wine REG_EXPAND_SZ / REG_MULTI_SZ shorthand: str(2):"..."
        if valueSlice.hasPrefix("str("), let quoteIdx = valueSlice.firstIndex(of: "\"") {
            guard let (valRaw, _) = extractQuotedLiteral(from: line, startingAt: quoteIdx) else {
                return nil
            }
            return (key, unescapeRegistryString(valRaw))
        }

        // Wine UTF-16LE hex string: hex(2):47,00,3a,00,...
        if valueSlice.hasPrefix("hex(2):") || valueSlice.hasPrefix("hex(1):") {
            if let colonIdx = valueSlice.firstIndex(of: ":") {
                let hexBody = valueSlice[valueSlice.index(after: colonIdx)...]
                if let decoded = decodeUTF16LEHexBytes(String(hexBody)) {
                    return (key, decoded)
                }
            }
        }

        return nil
    }

    private static func extractQuotedLiteral(
        from string: String,
        startingAt quoteStart: String.Index
    ) -> (String, String.Index)? {
        guard quoteStart < string.endIndex, string[quoteStart] == "\"" else {
            return nil
        }
        var idx = string.index(after: quoteStart)
        let contentStart = idx
        var escaped = false
        while idx < string.endIndex {
            let ch = string[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                let raw = String(string[contentStart..<idx])
                return (raw, string.index(after: idx))
            }
            idx = string.index(after: idx)
        }
        return nil
    }

    private static func decodeUTF16LEHexBytes(_ hexList: String) -> String? {
        var bytes: [UInt8] = []
        for token in hexList.split(separator: ",") {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count == 2,
                  let hi = asciiHexValue(t[t.startIndex]),
                  let lo = asciiHexValue(t[t.index(after: t.startIndex)])
            else {
                return nil
            }
            bytes.append((hi << 4) | lo)
        }
        guard bytes.count >= 2, bytes.count % 2 == 0 else { return nil }
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var i = 0
        while i + 1 < bytes.count {
            let unit = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
            if unit == 0 {
                break
            }
            units.append(unit)
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func asciiHexValue(_ ch: Character) -> UInt8? {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return nil
        }
        switch scalar.value {
        case 0x30...0x39: return UInt8(scalar.value - 0x30)
        case 0x41...0x46: return UInt8(scalar.value - 0x41 + 10)
        case 0x61...0x66: return UInt8(scalar.value - 0x61 + 10)
        default: return nil
        }
    }

    private static func asciiLowercaseLetter(_ ch: Character) -> Character? {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return nil
        }
        if scalar.value >= 0x41 && scalar.value <= 0x5A {
            return Character(UnicodeScalar(scalar.value + 32)!)
        }
        if scalar.value >= 0x61 && scalar.value <= 0x7A {
            return ch
        }
        return nil
    }
}
