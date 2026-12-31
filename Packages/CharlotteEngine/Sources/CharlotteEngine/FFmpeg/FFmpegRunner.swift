// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import os

private let _ignoreSIGPIPEOnce: Void = {
    _ = Darwin.signal(SIGPIPE, SIG_IGN)
}()

/// Structured progress snapshot parsed from `ffmpeg -progress pipe:2`.
public struct FFmpegProgressUpdate: Sendable, Equatable {
    public let frame: Int64?
    public let outTimeMicroseconds: Int64?
    public let speed: String?

    public init(frame: Int64? = nil, outTimeMicroseconds: Int64? = nil, speed: String? = nil) {
        self.frame = frame
        self.outTimeMicroseconds = outTimeMicroseconds
        self.speed = speed
    }
}

/// Result returned after a managed subprocess completes and has been reaped.
public struct SubprocessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public var stderrText: String {
        String(decoding: stderr, as: UTF8.self)
    }

    public var stdoutText: String {
        String(decoding: stdout, as: UTF8.self)
    }

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Parses `ffmpeg -v level+info -nostats -progress pipe:2` stderr lines, matching upstream `stages/encode.py`.
public enum FFmpegStderrParser {
    private static let progressKeys: Set<String> = [
        "frame",
        "fps",
        "stream_0_0_q",
        "bitrate",
        "total_size",
        "out_time_us",
        "out_time_ms",
        "out_time",
        "dup_frames",
        "drop_frames",
        "speed",
        "progress",
    ]

    private static let levelMap: [String: LogLevel] = [
        "panic": .error,
        "fatal": .error,
        "error": .error,
        "warning": .warning,
        "info": .info,
        "verbose": .debug,
        "debug": .debug,
        "trace": .debug,
    ]

    private static let levelTagRegex = try! NSRegularExpression(
        pattern: #"\[(panic|fatal|error|warning|info|verbose|debug|trace)\]"#
    )

    public enum ParsedLine: Sendable, Equatable {
        case progress(FFmpegProgressUpdate)
        case progressMetadata
        case log(level: LogLevel, message: String)
        case empty
    }

    public static func parse(line rawLine: String) -> ParsedLine {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }

        if let eqIndex = trimmed.firstIndex(of: "=") {
            let key = String(trimmed[..<eqIndex])
            let value = String(trimmed[trimmed.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            if progressKeys.contains(key) {
                switch key {
                case "frame":
                    if let frame = Int64(value) {
                        return .progress(FFmpegProgressUpdate(frame: frame))
                    }
                    return .progressMetadata
                case "out_time_us":
                    if let us = Int64(value) {
                        return .progress(FFmpegProgressUpdate(outTimeMicroseconds: us))
                    }
                    return .progressMetadata
                case "speed":
                    return .progress(FFmpegProgressUpdate(speed: value))
                default:
                    return .progressMetadata
                }
            }
        }

        let ns = trimmed as NSString
        if let match = levelTagRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
            let tagWord = ns.substring(with: match.range(at: 1))
            let fullTag = ns.substring(with: match.range)
            let level = levelMap[tagWord] ?? .info
            let cleaned: String
            if let range = trimmed.range(of: "\(fullTag) ") {
                cleaned = trimmed.replacingCharacters(in: range, with: "")
            } else if let range = trimmed.range(of: fullTag) {
                cleaned = trimmed.replacingCharacters(in: range, with: "").trimmingCharacters(in: .whitespaces)
            } else {
                cleaned = trimmed
            }
            return .log(level: level, message: cleaned)
        }

        return .log(level: .info, message: trimmed)
    }
}

/// Reference-counted POSIX file descriptor wrapper preventing concurrent use-after-close
/// and FD-number reuse corruption when one thread is mid-`read`/`write` and another requests close.
internal final class SafePipeFD: Sendable {
    private struct State {
        var fd: Int32
        var activeIO: Int = 0
        var closeRequested: Bool = false
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(_ fd: Int32) {
        self.lock = OSAllocatedUnfairLock(initialState: State(fd: fd))
    }

    deinit {
        requestClose()
    }

    /// Acquires a borrowed FD for the duration of `body`, deferring `Darwin.close` until `body` returns.
    func withFD<R>(_ body: (Int32) throws -> R) rethrows -> R? {
        let borrowed: Int32? = lock.withLock { s in
            guard s.fd >= 0, !s.closeRequested else { return nil }
            s.activeIO += 1
            return s.fd
        }
        guard let fd = borrowed else {
            return nil
        }
        defer {
            let fdToClose: Int32 = lock.withLock { s in
                s.activeIO -= 1
                if s.activeIO == 0, s.closeRequested, s.fd >= 0 {
                    let closing = s.fd
                    s.fd = -1
                    return closing
                }
                return -1
            }
            if fdToClose >= 0 {
                _ = Darwin.close(fdToClose)
            }
        }
        return try body(fd)
    }

    /// Marks the descriptor for closure; closes immediately if idle, or defers until in-flight I/O exits.
    func requestClose() {
        let fdToClose: Int32 = lock.withLock { s in
            s.closeRequested = true
            if s.activeIO == 0, s.fd >= 0 {
                let closing = s.fd
                s.fd = -1
                return closing
            }
            return -1
        }
        if fdToClose >= 0 {
            _ = Darwin.close(fdToClose)
        }
    }
}

/// POSIX `posix_spawn`-managed child process running in its own process group (`pgid == pid`)
/// with deterministic single-owner `waitpid` reaping, FD-reuse-safe pipe handles, and
/// `SIGTERM` -> grace -> `SIGKILL` teardown.
public final class ManagedChildProcess: @unchecked Sendable {
    public let pid: pid_t

    private let condition = NSCondition()
    private var reaped = false
    private var exitCodeValue: Int32 = -1
    private let stdinPipeFD: SafePipeFD
    private let stdoutPipeFD: SafePipeFD
    private let stderrPipeFD: SafePipeFD
    private let onReaped: (@Sendable () -> Void)?

    /// Spawns `executableURL` with `arguments` in a dedicated POSIX process group (`setpgid`).
    public init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pipeStdin: Bool = false,
        captureStdout: Bool = false,
        captureStderr: Bool = true,
        onReaped: (@Sendable () -> Void)? = nil
    ) throws {
        _ = _ignoreSIGPIPEOnce
        self.onReaped = onReaped

        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]

        func closePipePair(_ pair: inout [Int32]) {
            if pair[0] >= 0 { _ = Darwin.close(pair[0]); pair[0] = -1 }
            if pair[1] >= 0 { _ = Darwin.close(pair[1]); pair[1] = -1 }
        }

        do {
            if pipeStdin {
                guard Darwin.pipe(&stdinPipe) == 0 else {
                    throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: errno)
                }
                _ = Darwin.fcntl(stdinPipe[0], F_SETFD, FD_CLOEXEC)
                _ = Darwin.fcntl(stdinPipe[1], F_SETFD, FD_CLOEXEC)
            }
            if captureStdout {
                guard Darwin.pipe(&stdoutPipe) == 0 else {
                    throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: errno)
                }
                _ = Darwin.fcntl(stdoutPipe[0], F_SETFD, FD_CLOEXEC)
                _ = Darwin.fcntl(stdoutPipe[1], F_SETFD, FD_CLOEXEC)
            }
            if captureStderr {
                guard Darwin.pipe(&stderrPipe) == 0 else {
                    throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: errno)
                }
                _ = Darwin.fcntl(stderrPipe[0], F_SETFD, FD_CLOEXEC)
                _ = Darwin.fcntl(stderrPipe[1], F_SETFD, FD_CLOEXEC)
            }

            var fileActions: posix_spawn_file_actions_t?
            var rc = posix_spawn_file_actions_init(&fileActions)
            guard rc == 0 else {
                throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: rc)
            }
            defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

            if pipeStdin {
                _ = posix_spawn_file_actions_adddup2(&fileActions, stdinPipe[0], STDIN_FILENO)
            } else {
                _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            }

            if captureStdout {
                _ = posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
            } else {
                _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            }

            if captureStderr {
                _ = posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
            } else {
                _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            }

            var attr: posix_spawnattr_t?
            rc = posix_spawnattr_init(&attr)
            guard rc == 0 else {
                throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: rc)
            }
            defer { _ = posix_spawnattr_destroy(&attr) }

            // Place child in its own process group (`pgid == pid`) and close all unrelated parent FDs on exec.
            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
            _ = posix_spawnattr_setflags(&attr, flags)
            _ = posix_spawnattr_setpgroup(&attr, 0)

            let argvStrings = [executableURL.path] + arguments
            var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
            argv.append(nil)
            defer {
                for ptr in argv where ptr != nil { free(ptr) }
            }

            let envStrings = environment.map { "\($0.key)=\($0.value)" }
            var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
            envp.append(nil)
            defer {
                for ptr in envp where ptr != nil { free(ptr) }
            }

            var childPID: pid_t = 0
            let spawnResult = executableURL.path.withCString { cExec in
                posix_spawn(&childPID, cExec, &fileActions, &attr, &argv, &envp)
            }
            guard spawnResult == 0, childPID > 0 else {
                throw EngineError.processSpawnFailed(executable: executableURL.path, errnoCode: spawnResult)
            }

            // Ensure the child process is not throttled into Darwin background QoS / App Nap.
            _ = Darwin.setpriority(PRIO_DARWIN_PROCESS, id_t(childPID), 0)

            // Close child-side pipe endpoints in parent immediately.
            if stdinPipe[0] >= 0 { _ = Darwin.close(stdinPipe[0]); stdinPipe[0] = -1 }
            if stdoutPipe[1] >= 0 { _ = Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1 }
            if stderrPipe[1] >= 0 { _ = Darwin.close(stderrPipe[1]); stderrPipe[1] = -1 }

            self.pid = childPID
            self.stdinPipeFD = SafePipeFD(stdinPipe[1])
            self.stdoutPipeFD = SafePipeFD(stdoutPipe[0])
            self.stderrPipeFD = SafePipeFD(stderrPipe[0])

            startReaperThread()
        } catch {
            closePipePair(&stdinPipe)
            closePipePair(&stdoutPipe)
            closePipePair(&stderrPipe)
            throw error
        }
    }

    deinit {
        if !isReaped {
            terminateAndReap(gracePeriod: 0.25)
        }
        closeStdin()
        closeStdout()
        closeStderr()
    }

    /// True once `waitpid` has reaped the child process.
    public var isReaped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return reaped
    }

    /// Writes `data` completely to the child's stdin pipe without FD-reuse hazards.
    public func writeStdin(_ data: Data) throws {
        let didWrite: Bool? = try stdinPipeFD.withFD { fd in
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return true }
                var writtenTotal = 0
                while writtenTotal < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: writtenTotal), raw.count - writtenTotal)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    if n == 0 {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
                    }
                    writtenTotal += n
                }
                return true
            }
        }
        if didWrite == nil {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }
    }

    /// Requests closing the child's stdin pipe cleanly (deferred safely if a write is currently in flight).
    public func closeStdin() {
        stdinPipeFD.requestClose()
    }

    /// Reads up to `exactByteCount` bytes from stdout (returning fewer only on EOF or close).
    public func readStdoutExactly(_ exactByteCount: Int) -> Data {
        guard exactByteCount > 0 else { return Data() }
        let result: Data? = stdoutPipeFD.withFD { fd in
            var buffer = [UInt8](repeating: 0, count: exactByteCount)
            var offset = 0
            while offset < exactByteCount {
                let n = buffer.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress!.advanced(by: offset), exactByteCount - offset)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 {
                    break
                }
                offset += n
            }
            if offset == exactByteCount {
                return Data(buffer)
            }
            return Data(buffer.prefix(offset))
        }
        return result ?? Data()
    }

    /// Drains all remaining bytes from stdout and closes the descriptor safely.
    public func drainStdout() -> Data {
        let data = stdoutPipeFD.withFD { fd in
            Self.readAll(from: fd)
        } ?? Data()
        stdoutPipeFD.requestClose()
        return data
    }

    /// Drains stderr, streaming complete lines to `onLine` as they arrive, and closes the descriptor safely.
    public func drainStderr(onLine: (@Sendable (String) -> Void)? = nil) -> Data {
        let data = stderrPipeFD.withFD { fd -> Data in
            var all = Data()
            var pending = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = chunk.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress!, raw.count)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 {
                    break
                }
                let slice = chunk[0..<n]
                all.append(contentsOf: slice)
                if let onLine {
                    pending.append(contentsOf: slice)
                    while let newlineIndex = pending.firstIndex(of: 0x0A) {
                        let lineData = pending[..<newlineIndex]
                        let line = String(decoding: lineData, as: UTF8.self)
                        onLine(line)
                        pending.removeSubrange(...newlineIndex)
                    }
                }
            }
            if let onLine, !pending.isEmpty {
                onLine(String(decoding: pending, as: UTF8.self))
            }
            return all
        } ?? Data()
        stderrPipeFD.requestClose()
        return data
    }

    public func closeStdout() {
        stdoutPipeFD.requestClose()
    }

    public func closeStderr() {
        stderrPipeFD.requestClose()
    }

    /// Blocks until the child process is reaped by the dedicated reaper thread and returns its exit code.
    public func waitUntilExit() -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        while !reaped {
            condition.wait()
        }
        return exitCodeValue
    }

    /// Deterministically terminates the child's entire POSIX process group:
    /// `SIGTERM` -> wait up to `gracePeriod` -> `SIGKILL` -> block until `waitpid` finishes reaping.
    ///
    /// Uses deferred FD closure so in-flight reader/writer threads exit cleanly via EOF/`EPIPE`
    /// without ever encountering POSIX FD-reuse corruption.
    @discardableResult
    public func terminateAndReap(gracePeriod: TimeInterval = 1.5) -> Int32 {
        stdinPipeFD.requestClose()

        condition.lock()
        if reaped {
            let code = exitCodeValue
            condition.unlock()
            return code
        }

        // Send SIGTERM to the entire process group (pgid == pid), falling back to single PID if needed.
        if Darwin.killpg(pid, SIGTERM) != 0 && errno == ESRCH {
            _ = Darwin.kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(max(0.0, gracePeriod))
        while !reaped {
            if !condition.wait(until: deadline) {
                break
            }
        }

        if !reaped {
            if Darwin.killpg(pid, SIGKILL) != 0 && errno == ESRCH {
                _ = Darwin.kill(pid, SIGKILL)
            }
            _ = Darwin.kill(pid, SIGKILL)
            while !reaped {
                condition.wait()
            }
        }

        let code = exitCodeValue
        condition.unlock()
        return code
    }

    // MARK: - Private Reaper & Read Helpers

    private func startReaperThread() {
        let childPID = self.pid
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var status: Int32 = 0
            while true {
                let result = Darwin.waitpid(childPID, &status, 0)
                if result == -1 && errno == EINTR {
                    continue
                }
                break
            }
            let decoded = Self.decodeWaitStatus(status)
            // Invoke onReaped BEFORE broadcasting `reaped = true` so callers unblocking from
            // waitUntilExit() / terminateAndReap() observe updated runner tracking synchronously.
            onReaped?()
            condition.lock()
            reaped = true
            exitCodeValue = decoded
            condition.broadcast()
            condition.unlock()
        }
    }

    internal static func decodeWaitStatus(_ status: Int32) -> Int32 {
        let low7 = status & 0x7F
        if low7 == 0 {
            return (status >> 8) & 0xFF
        }
        if low7 != 0x7F {
            return 128 + low7
        }
        return 128
    }

    private static func readAll(from fd: Int32) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                break
            }
            result.append(contentsOf: buffer[0..<n])
        }
        return result
    }
}

/// Manages `ffmpeg` capability probing, filter path escaping, child process tracking,
/// and cancellation-safe subprocess execution.
public final class FFmpegRunner: Sendable {
    public let locator: FFmpegLocator
    public let terminationGracePeriod: TimeInterval

    private struct EncoderCacheKey: Hashable, Sendable {
        let binaryURL: URL
        let encoderName: String
    }

    private let timestampScaleCache = OSAllocatedUnfairLock<[URL: Bool]>(initialState: [:])
    private let encoderSupportCache = OSAllocatedUnfairLock<[EncoderCacheKey: Bool]>(initialState: [:])
    private let activeProcesses = OSAllocatedUnfairLock<[ObjectIdentifier: ManagedChildProcess]>(initialState: [:])

    public init(
        locator: FFmpegLocator = FFmpegLocator(),
        terminationGracePeriod: TimeInterval = 1.5
    ) {
        self.locator = locator
        self.terminationGracePeriod = terminationGracePeriod
    }

    /// Resolves the `ffmpeg` binary URL or throws ``EngineError/ffmpegNotFound``.
    public func resolveFFmpegURL() throws -> URL {
        try locator.requireFFmpeg()
    }

    /// Escapes a filesystem path for an option value inside FFmpeg's `-vf` filter graph,
    /// matching upstream `utils/ffmpeg.py:filter_escape()` bit-for-bit.
    public static func filterEscape(_ value: String) -> String {
        // Pass 1: escape option-parser metacharacters (\, :, ')
        var step1 = ""
        step1.reserveCapacity(value.count + 8)
        for ch in value {
            if ch == "\\" || ch == ":" || ch == "'" {
                step1.append("\\")
            }
            step1.append(ch)
        }
        // Pass 2: escape filter-graph-parser metacharacters (\, ', [, ], ,, ;)
        var step2 = ""
        step2.reserveCapacity(step1.count + 8)
        for ch in step1 {
            if ch == "\\" || ch == "'" || ch == "[" || ch == "]" || ch == "," || ch == ";" {
                step2.append("\\")
            }
            step2.append(ch)
        }
        return step2
    }

    /// Probes `ffmpeg -hide_banner -h muxer=matroska` once per binary URL and caches whether
    /// `-timestamp_scale` is supported.
    public func supportsMatroskaTimestampScale(ffmpegURL: URL? = nil) async throws -> Bool {
        let resolved = try ffmpegURL ?? resolveFFmpegURL()
        if let cached = timestampScaleCache.withLock({ $0[resolved] }) {
            return cached
        }
        let result = try await runRaw(
            executableURL: resolved,
            arguments: ["-hide_banner", "-h", "muxer=matroska"],
            captureStdout: true,
            captureStderr: true
        )
        let combined = result.stdoutText + "\n" + result.stderrText
        let supported = combined.contains("-timestamp_scale")
        timestampScaleCache.withLock { $0[resolved] = supported }
        return supported
    }

    /// Probes `ffmpeg -hide_banner -h encoder=<encoderName>` once per `(binaryURL, encoderName)` pair
    /// and caches whether that encoder is compiled into `ffmpeg`.
    public func supportsEncoder(_ encoderName: String, ffmpegURL: URL? = nil) async throws -> Bool {
        let resolved = try ffmpegURL ?? resolveFFmpegURL()
        let key = EncoderCacheKey(binaryURL: resolved, encoderName: encoderName)
        if let cached = encoderSupportCache.withLock({ $0[key] }) {
            return cached
        }
        let result = try await runRaw(
            executableURL: resolved,
            arguments: ["-hide_banner", "-h", "encoder=\(encoderName)"],
            captureStdout: true,
            captureStderr: true
        )
        let combined = result.stdoutText + "\n" + result.stderrText
        let supported = result.exitCode == 0
            && combined.contains("Encoder \(encoderName)")
            && !combined.contains("is not recognized by FFmpeg")
        encoderSupportCache.withLock { $0[key] = supported }
        return supported
    }

    /// Clears cached capability probe results (useful in tests).
    public func clearCapabilityCache() {
        timestampScaleCache.withLock { $0.removeAll() }
        encoderSupportCache.withLock { $0.removeAll() }
    }

    /// Spawns a tracked streaming child process registered for deterministic group termination.
    public func spawnTracked(
        executableURL: URL,
        arguments: [String],
        pipeStdin: Bool = false,
        captureStdout: Bool = false,
        captureStderr: Bool = true
    ) throws -> ManagedChildProcess {
        let holder = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)
        let process = try ManagedChildProcess(
            executableURL: executableURL,
            arguments: arguments,
            environment: locator.environment,
            pipeStdin: pipeStdin,
            captureStdout: captureStdout,
            captureStderr: captureStderr
        ) { [weak self] in
            guard let self, let id = holder.withLock({ $0 }) else { return }
            self.activeProcesses.withLock { _ = $0.removeValue(forKey: id) }
        }
        let id = ObjectIdentifier(process)
        holder.withLock { $0 = id }
        activeProcesses.withLock { $0[id] = process }
        if process.isReaped {
            activeProcesses.withLock { _ = $0.removeValue(forKey: id) }
        }
        return process
    }

    /// Returns the number of currently active (not yet reaped) tracked child processes.
    public var activeProcessCount: Int {
        activeProcesses.withLock { $0.count }
    }

    /// Synchronously terminates (`SIGTERM` -> grace -> `SIGKILL`) and reaps every tracked child process.
    ///
    /// Prefer ``terminateAllActiveProcessesAsync(gracePeriod:)`` from Swift Concurrency contexts to
    /// avoid blocking the cooperative thread pool.
    public func terminateAllActiveProcesses(gracePeriod: TimeInterval? = nil) {
        let snapshot = activeProcesses.withLock { Array($0.values) }
        let grace = gracePeriod ?? terminationGracePeriod
        if snapshot.isEmpty { return }
        let group = DispatchGroup()
        for process in snapshot {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = process.terminateAndReap(gracePeriod: grace)
                group.leave()
            }
        }
        group.wait()
    }

    /// Asynchronously terminates and reaps every tracked child process off the cooperative thread pool.
    public func terminateAllActiveProcessesAsync(gracePeriod: TimeInterval? = nil) async {
        let grace = gracePeriod ?? terminationGracePeriod
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                self.terminateAllActiveProcesses(gracePeriod: grace)
                continuation.resume()
            }
        }
    }

    /// Runs `ffmpeg` with `-y -v error -nostdin <arguments>`, throwing `EngineError.ffmpegFailed`
    /// on non-zero exit and guaranteeing process group teardown on Swift `Task` cancellation.
    public func runFFmpeg(
        arguments: [String],
        errorContext: String,
        stdinData: Data? = nil,
        ffmpegURL: URL? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let binary = try ffmpegURL ?? resolveFFmpegURL()
        var fullArgs = ["-y", "-v", "error", "-nostdin"]
        fullArgs.append(contentsOf: arguments)

        let result = try await runRaw(
            executableURL: binary,
            arguments: fullArgs,
            stdinData: stdinData,
            captureStdout: false,
            captureStderr: true,
            onStderrLine: onStderrLine
        )
        if result.exitCode != 0 {
            throw EngineError.ffmpegFailed(
                context: errorContext,
                exitCode: result.exitCode,
                stderr: result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// Runs any executable with full POSIX process-group isolation and deterministic cancellation reaping.
    public func runRaw(
        executableURL: URL,
        arguments: [String],
        stdinData: Data? = nil,
        captureStdout: Bool = false,
        captureStderr: Bool = true,
        gracePeriod: TimeInterval? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> SubprocessResult {
        try Task.checkCancellation()
        let process = try spawnTracked(
            executableURL: executableURL,
            arguments: arguments,
            pipeStdin: stdinData != nil,
            captureStdout: captureStdout,
            captureStderr: captureStderr
        )
        let grace = gracePeriod ?? terminationGracePeriod
        let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

        let result: SubprocessResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SubprocessResult, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let group = DispatchGroup()
                    let stdoutBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                    let stderrBox = OSAllocatedUnfairLock<Data>(initialState: Data())

                    if let stdinData {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            try? process.writeStdin(stdinData)
                            process.closeStdin()
                            group.leave()
                        }
                    }

                    if captureStdout {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let data = process.drainStdout()
                            stdoutBox.withLock { $0 = data }
                            group.leave()
                        }
                    }

                    if captureStderr {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let data = process.drainStderr(onLine: onStderrLine)
                            stderrBox.withLock { $0 = data }
                            group.leave()
                        }
                    }

                    let exitCode = process.waitUntilExit()
                    group.wait()

                    if cancelledFlag.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(
                            returning: SubprocessResult(
                                exitCode: exitCode,
                                stdout: stdoutBox.withLock { $0 },
                                stderr: stderrBox.withLock { $0 }
                            )
                        )
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            DispatchQueue.global(qos: .userInitiated).async {
                _ = process.terminateAndReap(gracePeriod: grace)
            }
        }
        try Task.checkCancellation()
        return result
    }
}
