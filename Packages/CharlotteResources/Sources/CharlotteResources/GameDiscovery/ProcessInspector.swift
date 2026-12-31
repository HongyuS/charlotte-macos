import Darwin
import Foundation

/// Snapshot of a running macOS process inspected via Darwin `libproc` and `sysctl(KERN_PROCARGS2)`.
public struct InspectedProcess: Sendable, Equatable, Hashable {
    public let pid: pid_t
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]

    public var winePrefix: String? {
        environment["WINEPREFIX"]
    }

    public init(
        pid: pid_t,
        executablePath: String,
        arguments: [String],
        environment: [String: String]
    ) {
        self.pid = pid
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
    }
}

/// Matched live Genshin Impact process running under Wine on macOS.
public struct RunningGenshinProcess: Sendable, Equatable, Hashable {
    public let pid: pid_t
    public let region: GameRegion
    public let matchedExecutableArgument: String
    public let winePrefix: String?

    public init(
        pid: pid_t,
        region: GameRegion,
        matchedExecutableArgument: String,
        winePrefix: String?
    ) {
        self.pid = pid
        self.region = region
        self.matchedExecutableArgument = matchedExecutableArgument
        self.winePrefix = winePrefix
    }
}

/// Native Darwin process inspector using `proc_listallpids`, `proc_pidpath`, and `sysctl(KERN_PROCARGS2)`.
public enum ProcessInspector: Sendable {
    /// Non-Genshin executables explicitly excluded from process matching to prevent cross-game
    /// or helper false positives.
    public static let excludedExecutableNames: Set<String> = [
        "starrail.exe",
        "zenlesszonezero.exe",
        "bh3.exe",
        "beyondeditor.exe",
        "petitplanet.exe",
        "zfgamebrowser.exe",
    ]

    /// Lists all active PIDs on the host via `proc_listallpids`.
    public static func listAllPIDs() -> [pid_t] {
        let initialCount = Darwin.proc_listallpids(nil, 0)
        guard initialCount > 0 else { return [] }

        let capacity = Int(initialCount) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let returnedCount = pids.withUnsafeMutableBytes { rawBuf in
            Darwin.proc_listallpids(rawBuf.baseAddress, Int32(rawBuf.count))
        }
        guard returnedCount > 0 else { return [] }

        let count = min(Int(returnedCount), pids.count)
        return Array(pids.prefix(count)).filter { $0 > 0 }
    }

    /// Returns the executable path for `pid` via `proc_pidpath`.
    public static func executablePath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        let maxLen = Int(MAXPATHLEN) * 4
        var buffer = [CChar](repeating: 0, count: maxLen)
        let ret = Darwin.proc_pidpath(pid, &buffer, UInt32(maxLen))
        guard ret > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return String(cString: base)
        }
    }

    /// Inspects a single PID's executable path, `argv`, and `envp` via `sysctl(KERN_PROCARGS2)`.
    public static func inspectProcess(pid: pid_t) -> InspectedProcess? {
        guard pid > 0 else { return nil }
        guard let parsed = readProcArgs2(pid: pid) else {
            return nil
        }
        let execPath = executablePath(for: pid) ?? parsed.execPath
        return InspectedProcess(
            pid: pid,
            executablePath: execPath,
            arguments: parsed.arguments,
            environment: parsed.environment
        )
    }

    /// Snapshots all inspectable processes owned by the current user.
    public static func snapshotRunningProcesses() -> [InspectedProcess] {
        listAllPIDs().compactMap { inspectProcess(pid: $0) }
    }

    /// Filters inspected processes down to genuine running Genshin Impact (`GenshinImpact.exe` or
    /// `YuanShen.exe`) Wine processes, excluding other games and helper processes.
    public static func matchGenshinProcesses(in processes: [InspectedProcess]) -> [RunningGenshinProcess] {
        var matches: [RunningGenshinProcess] = []
        for proc in processes {
            if isExcluded(proc) {
                continue
            }
            if let (region, arg) = matchedGenshinArgument(in: proc) {
                matches.append(
                    RunningGenshinProcess(
                        pid: proc.pid,
                        region: region,
                        matchedExecutableArgument: arg,
                        winePrefix: proc.winePrefix
                    )
                )
            }
        }
        return matches
    }

    /// Extracts the final Windows/POSIX path component lowercased (e.g. `"G:\\foo\\YuanShen.exe"` -> `"yuanshen.exe"`).
    internal static func lowercasedExecutableBasename(_ pathOrArg: String) -> String {
        let trimmed = pathOrArg.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
        let lastSegment = trimmed.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
        return String(lastSegment ?? Substring(trimmed)).lowercased()
    }

    private static func isExcluded(_ proc: InspectedProcess) -> Bool {
        let execBase = lowercasedExecutableBasename(proc.executablePath)
        if excludedExecutableNames.contains(execBase) {
            return true
        }
        for arg in proc.arguments {
            let base = lowercasedExecutableBasename(arg)
            if excludedExecutableNames.contains(base) {
                return true
            }
        }
        return false
    }

    private static func matchedGenshinArgument(in proc: InspectedProcess) -> (GameRegion, String)? {
        for arg in proc.arguments {
            let base = lowercasedExecutableBasename(arg)
            if base == "genshinimpact.exe" {
                return (.global, arg)
            }
            if base == "yuanshen.exe" {
                return (.cn, arg)
            }
        }
        let execBase = lowercasedExecutableBasename(proc.executablePath)
        if execBase == "genshinimpact.exe" {
            return (.global, proc.executablePath)
        }
        if execBase == "yuanshen.exe" {
            return (.cn, proc.executablePath)
        }
        return nil
    }

    // MARK: - Private `sysctl(KERN_PROCARGS2)` Parser

    private struct RawProcArgs2 {
        let execPath: String
        let arguments: [String]
        let environment: [String: String]
    }

    private static func readProcArgs2(pid: pid_t) -> RawProcArgs2? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0

        guard Darwin.sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size
        else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: size)
        guard Darwin.sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size
        else {
            return nil
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: 0, as: Int32.self)
        }
        guard argc >= 0 && argc < 65_536 else { return nil }

        var cursor = MemoryLayout<Int32>.size

        func readCString() -> String? {
            guard cursor < size else { return nil }
            var end = cursor
            while end < size && buffer[end] != 0 {
                end += 1
            }
            let str = String(decoding: buffer[cursor..<end], as: UTF8.self)
            cursor = min(end + 1, size)
            return str
        }

        guard let execPath = readCString() else { return nil }

        while cursor < size && buffer[cursor] == 0 {
            cursor += 1
        }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard let arg = readCString() else { break }
            arguments.append(arg)
        }

        while cursor < size && buffer[cursor] == 0 {
            cursor += 1
        }

        var environment: [String: String] = [:]
        while cursor < size {
            if buffer[cursor] == 0 {
                break
            }
            guard let entry = readCString(), !entry.isEmpty else { break }
            if let eq = entry.firstIndex(of: "=") {
                let key = String(entry[..<eq])
                let val = String(entry[entry.index(after: eq)...])
                environment[key] = val
            }
        }

        return RawProcArgs2(execPath: execPath, arguments: arguments, environment: environment)
    }
}
