// SPDX-License-Identifier: GPL-3.0-only

import CharlotteEngine
import CharlotteResources
import Darwin
import Dispatch
import Foundation
import os

/// Thread-safe stdout/stderr output writer for console and NDJSON modes.
private final class CLIOutputWriter: Sendable {
    let jsonMode: Bool
    private let lock = OSAllocatedUnfairLock()

    init(jsonMode: Bool) {
        self.jsonMode = jsonMode
    }

    func writeStdout(_ line: String) {
        lock.withLock {
            let data = Data((line + "\n").utf8)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    func writeStderr(_ line: String) {
        lock.withLock {
            let data = Data((line + "\n").utf8)
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }

    func emit(_ event: EngineEvent) {
        if jsonMode {
            if let line = try? event.ndjsonLine() {
                writeStdout(line)
            }
            if case .log(let level, let message) = event, level == .debug || level == .info {
                writeStderr("[\(level.rawValue)] \(message)")
            }
            return
        }

        switch event {
        case .sessionStart:
            break
        case .log(let level, let message):
            switch level {
            case .error, .warning:
                writeStderr("[\(level.rawValue.uppercased())] \(message)")
            case .info:
                writeStdout(message)
            case .debug:
                break
            }
        case .error(let file, let message):
            if file.isEmpty {
                writeStderr("ERROR: \(message)")
            } else {
                writeStderr("ERROR [\(file)]: \(message)")
            }
        case .cancelled(let file):
            writeStderr("Cancelled during \(file).")
        case .stageStart, .stageEnd, .progress, .jobStart, .jobSkipped, .result, .probe, .crack, .crackSummary:
            break
        }
    }
}

/// Optional stdin NDJSON command reader (`{"type":"cancel"}` / `{"type":"skip","file":"..."}`)
/// active when running under `--json` with a piped stdin.
private func startJSONCommandReaderIfPiped(engine: CutsceneEngine) {
    guard Darwin.isatty(STDIN_FILENO) == 0 else { return }
    DispatchQueue.global(qos: .userInitiated).async {
        while let line = Swift.readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmdType = obj["type"] as? String else {
                continue
            }
            switch cmdType {
            case "cancel":
                engine.cancel()
            case "skip":
                if let file = obj["file"] as? String {
                    engine.skip(fileName: file)
                }
            default:
                break
            }
        }
    }
}

@main
struct CharlotteCLI {
    static func main() async {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let wantsJSON = rawArgs.contains("--json") || rawArgs.contains("-json")
        let writer = CLIOutputWriter(jsonMode: wantsJSON)

        let config: CLIConfiguration
        do {
            config = try CLIArgumentParser.parse(arguments: rawArgs)
        } catch {
            if wantsJSON {
                writer.emit(.sessionStart(version: CharlotteVersion.current))
                writer.emit(.error(file: "", message: error.localizedDescription))
            } else {
                writer.writeStderr("Error: \(error.localizedDescription)")
            }
            Darwin.exit(1)
        }

        switch config.mode {
        case .help:
            writer.writeStdout(CLIArgumentParser.usageText)
            Darwin.exit(0)
        case .version:
            writer.writeStdout(CharlotteVersion.banner)
            Darwin.exit(0)
        case .probe, .crack, .process:
            break
        }

        var env = ProcessInfo.processInfo.environment
        if let langOverride = config.languageOverride {
            env["CHARLOTTE_LANG"] = langOverride
        }
        let localization = LocalizationStore(environment: env)
        let paths = CharlottePaths.resolve(environment: env)
        let keysDatabase = KeysDatabase(paths: paths, manualKey: config.manualKey)
        let ffmpegRunner = FFmpegRunner(locator: FFmpegLocator(environment: env))
        let modelLocator = ArtCNNModelLocator(environment: env)
        let videoProcessor: (any VideoFrameProcessing)? = try? CharlotteGPUVideoProcessor(
            modelLocator: modelLocator,
            ffmpegRunner: ffmpegRunner
        )
        let engine = CutsceneEngine(
            paths: paths,
            keysDatabase: keysDatabase,
            ffmpegRunner: ffmpegRunner,
            videoProcessor: videoProcessor,
            localization: localization
        )

        if config.jsonOutput {
            startJSONCommandReaderIfPiped(engine: engine)
        }

        // Install deterministic SIGINT / SIGTERM handlers cancelling the active task and reaping all ffmpeg children.
        _ = Darwin.signal(SIGINT, SIG_IGN)
        _ = Darwin.signal(SIGTERM, SIG_IGN)

        let signalQueue = DispatchQueue(label: "charlotte.cli.signals", qos: .userInitiated)
        let receivedSignal = OSAllocatedUnfairLock<Int32?>(initialState: nil)

        let runTask = Task<Int32, Never> {
            switch config.mode {
            case .probe:
                _ = await engine.probeAll(usmURLs: config.inputPaths) { event in
                    writer.emit(event)
                }
                return 0
            case .crack:
                _ = await engine.crackAll(
                    usmURLs: config.inputPaths,
                    persistRecoveredKeys: false
                ) { event in
                    writer.emit(event)
                }
                return 0
            case .process:
                do {
                    let summary = try await engine.processAll(
                        usmURLs: config.inputPaths,
                        outputDirectory: config.outputDirectory,
                        options: config.options
                    ) { event in
                        writer.emit(event)
                    }
                    if summary.cancelledAtFile != nil {
                        return 130
                    }
                    if summary.failureCount > 0 {
                        let msg = localization.cli("FILES_FAILED", values: [
                            "failed": String(summary.failureCount),
                            "total": String(summary.totalFiles),
                        ])
                        writer.emit(.log(level: .warning, message: msg))
                        return 1
                    }
                    return 0
                } catch {
                    writer.emit(.error(file: "", message: error.localizedDescription))
                    return 1
                }
            case .help, .version:
                return 0
            }
        }

        let handleSignal: @Sendable (Int32) -> Void = { sig in
            receivedSignal.withLock { current in
                if current == nil {
                    current = sig
                }
            }
            engine.cancel()
            runTask.cancel()
        }

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        sigIntSource.setEventHandler { handleSignal(SIGINT) }
        sigIntSource.resume()

        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        sigTermSource.setEventHandler { handleSignal(SIGTERM) }
        sigTermSource.resume()

        let taskExitCode = await runTask.value

        sigIntSource.cancel()
        sigTermSource.cancel()

        // Ensure all child ffmpeg processes are completely reaped before process exit.
        engine.ffmpegRunner.terminateAllActiveProcesses()

        if let sig = receivedSignal.withLock({ $0 }) {
            Darwin.exit(128 + sig)
        }
        Darwin.exit(taskExitCode)
    }
}
