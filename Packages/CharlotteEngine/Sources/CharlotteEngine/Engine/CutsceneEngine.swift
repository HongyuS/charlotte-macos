// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import CharlotteResources
import Foundation
import os

/// Scoped `ProcessInfo` activity assertion preventing macOS App Nap and idle system sleep
/// across ALL active conversion modes (`probe`, `crack`, lossless, splice, full re-encode).
internal final class ProcessActivityAssertion: @unchecked Sendable {
    private struct TokenBox: @unchecked Sendable {
        var token: (any NSObjectProtocol)?
    }

    private let tokenLock: OSAllocatedUnfairLock<TokenBox>

    init(reason: String) {
        let token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: reason
        )
        self.tokenLock = OSAllocatedUnfairLock(initialState: TokenBox(token: token))
    }

    func end() {
        let box = tokenLock.withLock { current -> TokenBox in
            let existing = current
            current.token = nil
            return existing
        }
        if let token = box.token {
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    deinit {
        end()
    }
}

/// Thread-safe per-run cancellation and per-file skip coordinator.
internal final class RunControlState: @unchecked Sendable {
    private struct State {
        var batchCancelled: Bool = false
        var currentFile: String?
        var requestedSkipFile: String?
        var currentJobTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func reset() {
        lock.withLock { s in
            s.batchCancelled = false
            s.currentFile = nil
            s.requestedSkipFile = nil
            s.currentJobTask = nil
        }
    }

    func beginFile(_ fileName: String) {
        lock.withLock { s in
            s.currentFile = fileName
        }
    }

    func setActiveJobTask(_ task: Task<Void, Never>?) {
        let shouldCancelImmediately = lock.withLock { s -> Bool in
            s.currentJobTask = task
            if s.batchCancelled {
                return true
            }
            if let skip = s.requestedSkipFile, let current = s.currentFile, skip == current {
                return true
            }
            return false
        }
        if shouldCancelImmediately {
            task?.cancel()
        }
    }

    func endFile() {
        lock.withLock { s in
            s.currentFile = nil
            s.currentJobTask = nil
        }
    }

    var isBatchCancelled: Bool {
        lock.withLock { $0.batchCancelled }
    }

    func requestCancel() {
        let task = lock.withLock { s -> Task<Void, Never>? in
            s.batchCancelled = true
            return s.currentJobTask
        }
        task?.cancel()
    }

    func requestSkip(fileName: String) {
        let task = lock.withLock { s -> Task<Void, Never>? in
            s.requestedSkipFile = fileName
            if s.currentFile == fileName {
                return s.currentJobTask
            }
            return nil
        }
        task?.cancel()
    }

    /// Evaluates cancellation (highest precedence) and file-scoped skip state.
    func checkControl(for fileName: String) throws {
        enum Action {
            case proceed
            case cancel
            case skip
        }

        let action = lock.withLock { s -> Action in
            if s.batchCancelled {
                return .cancel
            }
            if let skip = s.requestedSkipFile {
                if skip == fileName {
                    s.requestedSkipFile = nil
                    return .skip
                }
                // Drop stale skip targeting a file that already finished.
                if s.currentFile == fileName {
                    s.requestedSkipFile = nil
                }
            }
            return .proceed
        }

        switch action {
        case .proceed:
            try Task.checkCancellation()
        case .cancel:
            throw CancellationError()
        case .skip:
            throw EngineError.skippedOnRequest
        }
    }

    /// Checks whether a skip targeting `fileName` was requested (without overriding batch cancellation).
    func consumeSkipIfMatching(_ fileName: String) -> Bool {
        lock.withLock { s in
            guard !s.batchCancelled, s.requestedSkipFile == fileName else {
                return false
            }
            s.requestedSkipFile = nil
            return true
        }
    }
}

/// Core cutscene orchestration actor shared by `Charlotte.app` and headless `charlotte-cli`.
public actor CutsceneEngine {
    public typealias EventHandler = @Sendable (EngineEvent) -> Void

    public nonisolated let paths: CharlottePaths
    public nonisolated let keysDatabase: KeysDatabase
    public nonisolated let subtitleSyncManager: SubtitleSyncManager
    public nonisolated let fontManager: FontManager
    public nonisolated let ffmpegRunner: FFmpegRunner
    public nonisolated let fontSubsetter: any FontSubsetting
    public nonisolated let videoProcessor: (any VideoFrameProcessing)?
    public nonisolated let matroskaMuxer: MatroskaMuxer
    public nonisolated let audioTranscoder: AudioTranscoder
    public nonisolated let videoEncoder: VideoEncoder
    public nonisolated let cardSplicer: CardSplicer
    public nonisolated let recoveredKeysStore: RecoveredKeysStore
    public nonisolated let localization: LocalizationStore
    public nonisolated let captureProvider: (any CaptureFeatureProviding)?

    private let overrideFonts: [URL]?
    private let autoSyncSubtitles: Bool
    private let control = RunControlState()

    public init(
        paths: CharlottePaths = .resolve(),
        keysDatabase: KeysDatabase? = nil,
        subtitleSyncManager: SubtitleSyncManager? = nil,
        fontManager: FontManager? = nil,
        ffmpegRunner: FFmpegRunner = FFmpegRunner(),
        fontSubsetter: any FontSubsetting = DefaultFontSubsetter.makeDefault(),
        videoProcessor: (any VideoFrameProcessing)? = nil,
        matroskaMuxer: MatroskaMuxer? = nil,
        audioTranscoder: AudioTranscoder? = nil,
        videoEncoder: VideoEncoder? = nil,
        cardSplicer: CardSplicer? = nil,
        recoveredKeysStore: RecoveredKeysStore? = nil,
        localization: LocalizationStore = LocalizationStore(),
        captureProvider: (any CaptureFeatureProviding)? = nil,
        overrideFonts: [URL]? = nil,
        autoSyncSubtitles: Bool = true
    ) {
        self.paths = paths
        self.keysDatabase = keysDatabase ?? KeysDatabase(paths: paths)
        self.subtitleSyncManager = subtitleSyncManager ?? SubtitleSyncManager(paths: paths)
        self.fontManager = fontManager ?? FontManager(paths: paths)
        self.ffmpegRunner = ffmpegRunner
        self.fontSubsetter = fontSubsetter
        self.videoProcessor = videoProcessor
        self.matroskaMuxer = matroskaMuxer ?? MatroskaMuxer(ffmpegRunner: ffmpegRunner)
        self.audioTranscoder = audioTranscoder ?? AudioTranscoder(ffmpegRunner: ffmpegRunner)
        self.videoEncoder = videoEncoder ?? VideoEncoder(ffmpegRunner: ffmpegRunner)
        self.cardSplicer = cardSplicer ?? CardSplicer(ffmpegRunner: ffmpegRunner)
        self.recoveredKeysStore = recoveredKeysStore ?? RecoveredKeysStore(paths: paths)
        self.localization = localization
        self.captureProvider = captureProvider
        self.overrideFonts = overrideFonts
        self.autoSyncSubtitles = autoSyncSubtitles
    }

    // MARK: - Live Batch Controls (Safe to call while a batch is active)

    /// Requests skipping the named cutscene file (ignored if that file has already finished).
    public nonisolated func skip(fileName: String) {
        control.requestSkip(fileName: fileName)
    }

    /// Cancels the active batch immediately and terminates+reaps any running child `ffmpeg` processes.
    public nonisolated func cancel() {
        control.requestCancel()
        let runner = ffmpegRunner
        DispatchQueue.global(qos: .userInitiated).async {
            runner.terminateAllActiveProcesses()
        }
    }

    // MARK: - Probe Mode

    /// Probes every `.usm` file for cipher generation, decryption key availability, version, and local subtitles.
    public func probeAll(
        usmURLs: [URL],
        onEvent: EventHandler? = nil
    ) async -> [ProbeResult] {
        let activity = ProcessActivityAssertion(reason: "Charlotte probe batch")
        defer { activity.end() }

        control.reset()
        onEvent?(.sessionStart(version: CharlotteVersion.current))
        await keysDatabase.bootstrap()

        var results: [ProbeResult] = []
        results.reserveCapacity(usmURLs.count)

        for usmURL in usmURLs {
            if control.isBatchCancelled || Task.isCancelled {
                onEvent?(.cancelled(file: usmURL.lastPathComponent))
                break
            }
            let fileName = usmURL.lastPathComponent
            let stem = usmURL.deletingPathExtension().lastPathComponent
            do {
                let nonce = try UTFTableReader.videoNonce(at: usmURL)
                let isStreamCipher = nonce != nil
                let hasKey: Bool
                if isStreamCipher {
                    hasKey = (try await keysDatabase.streamKeys(forStem: stem)) != nil
                } else {
                    hasKey = (try await keysDatabase.videoKey(forStem: stem)) != nil
                        || recoveredKeysStore.lookupVideoKey(forStem: stem) != nil
                }
                let version = await keysDatabase.version(forStem: stem)
                let subtitles = SubtitleLanguage.allCases.compactMap { lang -> String? in
                    SubtitleSyncManager.localSubtitlePath(in: paths, stem: stem, language: lang) != nil
                        ? lang.rawValue
                        : nil
                }

                let probe = ProbeResult(
                    file: fileName,
                    stem: stem,
                    hasKey: hasKey,
                    version: version,
                    subtitles: subtitles,
                    streamCipher: isStreamCipher
                )
                results.append(probe)

                let keyText = hasKey
                    ? localization.cli("PROBE_KEY_FOUND")
                    : localization.cli("PROBE_KEY_MISSING")
                let subText = subtitles.isEmpty
                    ? localization.cli("PROBE_NONE")
                    : subtitles.joined(separator: ",")
                let msg = localization.cli("PROBE_RESULT", values: [
                    "name": fileName,
                    "key": keyText,
                    "subtitles": subText,
                ])
                onEvent?(.log(level: hasKey ? .info : .warning, message: msg))
                onEvent?(.probe(probe))
            } catch {
                let message = error.localizedDescription
                onEvent?(.error(file: fileName, message: message))
            }
        }

        return results
    }

    // MARK: - Crack Mode

    /// Attempts offline pre-7.1 key recovery for every `.usm` file without demuxing anything.
    public func crackAll(
        usmURLs: [URL],
        persistRecoveredKeys: Bool = false,
        onEvent: EventHandler? = nil
    ) async -> CrackSummary {
        let activity = ProcessActivityAssertion(reason: "Charlotte key recovery batch")
        defer { activity.end() }

        control.reset()
        onEvent?(.sessionStart(version: CharlotteVersion.current))

        var failures: [String: String] = [:]
        var recoveredCount = 0

        for usmURL in usmURLs {
            let fileName = usmURL.lastPathComponent
            let stem = usmURL.deletingPathExtension().lastPathComponent
            control.beginFile(fileName)
            onEvent?(.jobStart(file: fileName, stem: stem))

            do {
                try control.checkControl(for: fileName)
                let outcome = try await runCrackForSingleFile(
                    usmURL: usmURL,
                    persistRecoveredKey: persistRecoveredKeys,
                    onEvent: onEvent
                )
                if outcome.key != nil {
                    recoveredCount += 1
                } else {
                    failures[fileName] = outcome.reason ?? "Unrecoverable"
                }
            } catch is CancellationError {
                if control.consumeSkipIfMatching(fileName) {
                    let msg = localization.cli("SKIPPED_ON_REQUEST", values: ["name": fileName])
                    onEvent?(.log(level: .info, message: msg))
                    onEvent?(.jobSkipped(file: fileName, reason: .requested))
                    failures[fileName] = localization.cli("CRACK_SKIPPED")
                } else {
                    let msg = localization.cli("CANCELLED_DURING", values: ["name": fileName])
                    onEvent?(.log(level: .info, message: msg))
                    onEvent?(.cancelled(file: fileName))
                    control.endFile()
                    return CrackSummary(
                        recovered: recoveredCount,
                        unrecovered: failures.count,
                        failures: failures
                    )
                }
            } catch EngineError.skippedOnRequest {
                let msg = localization.cli("SKIPPED_ON_REQUEST", values: ["name": fileName])
                onEvent?(.log(level: .info, message: msg))
                onEvent?(.jobSkipped(file: fileName, reason: .requested))
                failures[fileName] = localization.cli("CRACK_SKIPPED")
            } catch {
                let detail = error.localizedDescription
                onEvent?(.error(file: fileName, message: detail))
                failures[fileName] = detail
            }
            control.endFile()
        }

        let summary = CrackSummary(
            recovered: recoveredCount,
            unrecovered: failures.count,
            failures: failures
        )
        onEvent?(.log(
            level: .info,
            message: localization.cli("CRACK_RECOVERED_COUNT", values: [
                "recovered": String(recoveredCount),
                "total": String(usmURLs.count),
            ])
        ))
        if !failures.isEmpty {
            onEvent?(.log(
                level: .warning,
                message: localization.cli("CRACK_NEED_OTHER_SOURCE", values: ["count": String(failures.count)])
            ))
            for (name, reason) in failures.sorted(by: { $0.key < $1.key }) {
                onEvent?(.log(level: .warning, message: "  \(name): \(reason)"))
            }
        }
        onEvent?(.crackSummary(summary))
        return summary
    }

    // MARK: - Full Processing Mode

    /// Processes a batch of `.usm` files into `.mkv` outputs with full `v3.0.2` robustness invariants.
    public func processAll(
        usmURLs: [URL],
        outputDirectory: URL,
        options: RunOptions,
        onEvent: EventHandler? = nil
    ) async throws -> BatchSummary {
        let activity = ProcessActivityAssertion(reason: "Charlotte cutscene conversion batch")
        defer { activity.end() }

        control.reset()
        onEvent?(.sessionStart(version: CharlotteVersion.current))

        do {
            try MatroskaMuxer.ensureOutputDirectory(outputDirectory)
        } catch let error as EngineError {
            onEvent?(.error(file: "", message: error.localizedDescription))
            throw error
        }

        await keysDatabase.bootstrap()

        if autoSyncSubtitles {
            onEvent?(.stageStart(stage: EngineStage.subtitles.rawValue, total: nil, unit: nil))
            _ = await subtitleSyncManager.sync()
            onEvent?(.stageEnd(stage: EngineStage.subtitles.rawValue))
        }

        let availableFonts: [URL]
        if let overrideFonts {
            availableFonts = overrideFonts
        } else {
            let sync = fontManager.ensureFontsCached()
            availableFonts = GameFontKind.allCases.compactMap { sync.cachedFonts[$0] }
        }

        var succeededFiles: [String] = []
        var notEncodedFiles: [String] = []
        var skippedFiles: [String] = []
        var failedFiles: [String: String] = [:]
        var cancelledAtFile: String?

        for usmURL in usmURLs {
            let fileName = usmURL.lastPathComponent
            let stem = usmURL.deletingPathExtension().lastPathComponent
            control.beginFile(fileName)

            let outcome = await runSingleFileControlled(
                usmURL: usmURL,
                outputDirectory: outputDirectory,
                options: options,
                availableFonts: availableFonts,
                onEvent: onEvent
            )

            control.endFile()

            switch outcome {
            case .completed(.ok):
                succeededFiles.append(fileName)
            case .completed(.encodeFailed):
                notEncodedFiles.append(fileName)
            case .skipped:
                skippedFiles.append(fileName)
            case .failed(let message):
                failedFiles[fileName] = message
            case .cancelled:
                cancelledAtFile = fileName
                onEvent?(.log(
                    level: .info,
                    message: localization.cli("CANCELLED_DURING", values: ["name": fileName])
                ))
                onEvent?(.cancelled(file: fileName))
                // Ensure any lingering subprocesses are reaped off the cooperative thread pool before returning.
                await ffmpegRunner.terminateAllActiveProcessesAsync()
                return BatchSummary(
                    totalFiles: usmURLs.count,
                    succeededFiles: succeededFiles,
                    notEncodedFiles: notEncodedFiles,
                    skippedFiles: skippedFiles,
                    failedFiles: failedFiles,
                    cancelledAtFile: cancelledAtFile
                )
            }
            _ = stem
        }

        if !notEncodedFiles.isEmpty {
            onEvent?(.log(
                level: .warning,
                message: localization.cli("FILES_NOT_ENCODED", values: ["count": String(notEncodedFiles.count)])
            ))
            for name in notEncodedFiles {
                onEvent?(.log(level: .warning, message: "  \(name)"))
            }
        }

        return BatchSummary(
            totalFiles: usmURLs.count,
            succeededFiles: succeededFiles,
            notEncodedFiles: notEncodedFiles,
            skippedFiles: skippedFiles,
            failedFiles: failedFiles,
            cancelledAtFile: nil
        )
    }

    /// Streams `EngineEvent` values asynchronously while executing ``processAll(usmURLs:outputDirectory:options:onEvent:)``.
    public nonisolated func processStream(
        usmURLs: [URL],
        outputDirectory: URL,
        options: RunOptions
    ) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await self.processAll(
                        usmURLs: usmURLs,
                        outputDirectory: outputDirectory,
                        options: options
                    ) { event in
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                self.cancel()
                task.cancel()
            }
        }
    }

    // MARK: - Private Per-File Execution

    private enum SingleFileOutcome: Sendable {
        case completed(ResultStatus)
        case skipped
        case failed(String)
        case cancelled
    }

    private enum EncodeOutcome: Sendable, Equatable {
        case notRequested
        case succeeded
        case failed
    }

    private func runSingleFileControlled(
        usmURL: URL,
        outputDirectory: URL,
        options: RunOptions,
        availableFonts: [URL],
        onEvent: EventHandler?
    ) async -> SingleFileOutcome {
        let fileName = usmURL.lastPathComponent
        let resultBox = OSAllocatedUnfairLock<SingleFileOutcome>(initialState: .cancelled)

        let jobTask = Task(priority: .userInitiated) {
            do {
                let outcome = try await self.processSingleUSM(
                    usmURL: usmURL,
                    outputDirectory: outputDirectory,
                    options: options,
                    availableFonts: availableFonts,
                    onEvent: onEvent
                )
                resultBox.withLock { $0 = outcome }
            } catch is CancellationError {
                if self.control.consumeSkipIfMatching(fileName) {
                    onEvent?(.log(
                        level: .info,
                        message: self.localization.cli("SKIPPED_ON_REQUEST", values: ["name": fileName])
                    ))
                    onEvent?(.jobSkipped(file: fileName, reason: .requested))
                    resultBox.withLock { $0 = .skipped }
                } else {
                    resultBox.withLock { $0 = .cancelled }
                }
            } catch EngineError.skippedOnRequest {
                onEvent?(.log(
                    level: .info,
                    message: self.localization.cli("SKIPPED_ON_REQUEST", values: ["name": fileName])
                ))
                onEvent?(.jobSkipped(file: fileName, reason: .requested))
                resultBox.withLock { $0 = .skipped }
            } catch {
                let message = error.localizedDescription
                onEvent?(.log(
                    level: .error,
                    message: self.localization.cli("PROCESS_FAILED", values: [
                        "name": fileName,
                        "error": message,
                    ])
                ))
                onEvent?(.error(file: fileName, message: message))
                resultBox.withLock { $0 = .failed(message) }
            }
        }

        control.setActiveJobTask(jobTask)
        await withTaskCancellationHandler {
            await jobTask.value
        } onCancel: {
            self.control.requestCancel()
            jobTask.cancel()
        }

        return resultBox.withLock { $0 }
    }

    private func processSingleUSM(
        usmURL: URL,
        outputDirectory: URL,
        options: RunOptions,
        availableFonts: [URL],
        onEvent: EventHandler?
    ) async throws -> SingleFileOutcome {
        let fileName = usmURL.lastPathComponent
        let stem = usmURL.deletingPathExtension().lastPathComponent

        onEvent?(.log(level: .info, message: localization.cli("PROCESSING", values: ["name": fileName])))
        // Emit job_start BEFORE checkpoint so a late skip for the previous file cannot skip this one.
        onEvent?(.jobStart(file: fileName, stem: stem))
        try control.checkControl(for: fileName)

        let perFileDir = outputDirectory.appendingPathComponent(stem, isDirectory: true)
        let finalMKV = (options.flatOutput ? outputDirectory : perFileDir)
            .appendingPathComponent("\(stem).mkv", isDirectory: false)

        if options.skipExisting && FileManager.default.fileExists(atPath: finalMKV.path) {
            onEvent?(.log(
                level: .info,
                message: localization.cli("SKIP_EXISTING_OUTPUT", values: ["name": fileName])
            ))
            onEvent?(.jobSkipped(file: fileName, reason: .exists))
            return .skipped
        }

        let nonce = try UTFTableReader.videoNonce(at: usmURL)
        let key: DecryptionKey?
        if nonce == nil {
            if let record = try await keysDatabase.decryptionKey(forStem: stem) {
                key = DecryptionKey(combined: record.combined, aesKey: record.aesKey)
            } else if let recoveredRecord = recoveredKeysStore.lookupDecryptionKey(forStem: stem) {
                key = DecryptionKey(combined: recoveredRecord.combined, aesKey: recoveredRecord.aesKey)
            } else {
                let recovered = try await runCrackForSingleFile(
                    usmURL: usmURL,
                    persistRecoveredKey: true,
                    onEvent: onEvent
                )
                key = recovered.key
            }
        } else {
            if let record = try await keysDatabase.streamKeys(forStem: stem) {
                key = DecryptionKey(combined: record.combined, aesKey: record.aesKey)
            } else {
                key = nil
            }
        }

        guard let resolvedKey = key else {
            onEvent?(.log(
                level: .warning,
                message: localization.cli("NO_KEYS_SKIPPING", values: ["name": fileName])
            ))
            onEvent?(.jobSkipped(file: fileName, reason: .noKey))
            return .skipped
        }

        try control.checkControl(for: fileName)

        try MatroskaMuxer.ensureOutputDirectory(perFileDir)
        let partialMKV = perFileDir.appendingPathComponent("\(stem).mkv.part", isDirectory: false)
        let createdLock = OSAllocatedUnfairLock<[URL]>(initialState: [partialMKV])

        let trackIntermediate: @Sendable (URL) -> Void = { url in
            createdLock.withLock { list in
                if !list.contains(url) {
                    list.append(url)
                }
            }
        }

        let resultStatus: ResultStatus
        do {
            // Stage 1: Demux USM (writes ONLY into perFileDir — never into source or Wine directories).
            let demuxResult = try await demuxWithProgress(
                usmURL: usmURL,
                key: resolvedKey,
                nonce: nonce,
                outputDirectory: perFileDir,
                onFileCreated: trackIntermediate,
                onEvent: onEvent
            )
            try control.checkControl(for: fileName)

            let videoURL = demuxResult.videoURL
            let hcaURLs = demuxResult.audioURLs
            let audioURLs = hcaURLs.map {
                $0.deletingPathExtension().appendingPathExtension(String(options.audioCodec.fileExtension.dropFirst()))
            }
            for audioURL in audioURLs {
                trackIntermediate(audioURL)
            }

            let subsFolder = perFileDir.appendingPathComponent("subs", isDirectory: true)

            // Resolve optional animated name card job.
            let cardJob: CardOverlayJob?
            if options.effectCards {
                let (prepared, missingFont) = CharlotteCardsEngine.prepareCardJob(
                    stem: stem,
                    language: options.defaultSubtitle,
                    cardsDataDirectory: paths.cardsDataDirectory,
                    fontURLs: availableFonts,
                    scriptsDirectory: subsFolder
                )
                if let missingFont {
                    onEvent?(.log(
                        level: .warning,
                        message: localization.cli("EFFECT_CARD_NO_FONT", values: [
                            "stem": stem,
                            "font": missingFont,
                        ])
                    ))
                } else if prepared != nil {
                    onEvent?(.log(
                        level: .info,
                        message: localization.cli("EFFECT_CARD_DRAWING", values: ["stem": stem])
                    ))
                }
                cardJob = prepared
            } else {
                cardJob = nil
            }
            let cardSound = cardJob?.sound

            // Stage 2: Parallel HCA -> FLAC/Opus transcoding.
            try await audioTranscoder.convertAll(
                hcaURLs: hcaURLs,
                audioURLs: audioURLs,
                key: resolvedKey,
                keepDecryptedHCA: options.keepIntermediates,
                codec: options.audioCodec,
                sound: cardSound
            )

            // Stage 3: Subtitles (.srt -> .ass) + font subsetting.
            let subtitleURLs = processSubtitles(stem: stem, outputDirectory: subsFolder, onEvent: onEvent)
            let fontSubsets: [URL]
            if !subtitleURLs.isEmpty && !availableFonts.isEmpty {
                fontSubsets = try fontSubsetter.subsetFonts(
                    fontURLs: availableFonts,
                    subtitleURLs: subtitleURLs,
                    outputDirectory: subsFolder
                )
            } else {
                fontSubsets = []
            }
            try control.checkControl(for: fileName)

            // Stage 4: Optional full video re-encode (tri-state matching upstream v3.0.2).
            let encodeOutcome = try await attemptFullVideoEncode(
                videoURL: videoURL,
                partialMKV: partialMKV,
                audioURLs: audioURLs,
                subtitleURLs: subtitleURLs,
                fontURLs: availableFonts,
                fontSubsets: fontSubsets,
                cardJob: cardJob,
                options: options,
                onEvent: onEvent
            )

            // Stage 5: Card-only splice and/or lossless fallback mux (`v3.0.2` encode_failed fidelity).
            var computedStatus: ResultStatus = (encodeOutcome == .failed) ? .encodeFailed : .ok
            if encodeOutcome != .succeeded {
                var splicedVideoURL: URL?
                if let cardJob {
                    do {
                        let throttler = ProgressThrottler()
                        onEvent?(.stageStart(stage: EngineStage.ffmpeg.rawValue, total: Int64(cardJob.frameRange.count), unit: "frames"))
                        defer { onEvent?(.stageEnd(stage: EngineStage.ffmpeg.rawValue)) }
                        splicedVideoURL = try await cardSplicer.spliceCard(
                            videoURL: videoURL,
                            cardJob: cardJob,
                            registerIntermediate: trackIntermediate
                        ) { current, total in
                            if throttler.shouldEmit(current: current, total: total) {
                                onEvent?(.progress(stage: EngineStage.ffmpeg.rawValue, current: current, total: total))
                            }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch EngineError.skippedOnRequest {
                        throw EngineError.skippedOnRequest
                    } catch {
                        onEvent?(.log(
                            level: .warning,
                            message: localization.cli("ENCODE_FALLBACK", values: ["stem": stem])
                        ))
                        splicedVideoURL = nil
                        computedStatus = .encodeFailed
                    }
                }

                if cardSound != nil && splicedVideoURL == nil {
                    // The lossless copy has no card, so re-convert audio without card SFX.
                    try await audioTranscoder.convertAll(
                        hcaURLs: hcaURLs,
                        audioURLs: audioURLs,
                        key: resolvedKey,
                        keepDecryptedHCA: options.keepIntermediates,
                        codec: options.audioCodec,
                        sound: nil
                    )
                }

                onEvent?(.log(level: .info, message: localization.cli("MUXING", values: ["stem": stem])))
                try await matroskaMuxer.muxLossless(
                    videoURL: splicedVideoURL ?? videoURL,
                    partialOutputURL: partialMKV,
                    audioURLs: audioURLs,
                    subtitleURLs: subtitleURLs,
                    fontURLs: fontSubsets,
                    defaultAudio: options.defaultAudio,
                    defaultSubtitle: options.defaultSubtitle
                )
            }

            try control.checkControl(for: fileName)
            resultStatus = computedStatus
        } catch {
            // Any error, skip, or cancellation BEFORE mux completion cleans up ALL intermediates including `.mkv.part`.
            if !options.keepIntermediates {
                let toClean = createdLock.withLock { $0 }
                cleanupIntermediates(toClean, perFileOutputDirectory: perFileDir, onEvent: onEvent)
            }
            throw error
        }

        // CRITICAL v3.0.2 INVARIANT (`cd7e43e`):
        // Detach completed `.mkv.part` BEFORE atomic replacement so a failed rename NEVER deletes a finished encode!
        let remainingIntermediates = createdLock.withLock { list -> [URL] in
            list.removeAll { $0 == partialMKV }
            return list
        }

        defer {
            if !options.keepIntermediates {
                cleanupIntermediates(remainingIntermediates, perFileOutputDirectory: perFileDir, onEvent: onEvent)
            }
        }

        try matroskaMuxer.finalizeOutput(partialURL: partialMKV, finalURL: finalMKV)

        onEvent?(.log(level: .info, message: localization.cli("CREATED", values: ["path": finalMKV.path])))
        onEvent?(.result(file: fileName, stem: stem, outputPath: finalMKV.path, status: resultStatus))
        return .completed(resultStatus)
    }

    // MARK: - Stage Helpers

    private func demuxWithProgress(
        usmURL: URL,
        key: DecryptionKey,
        nonce: UInt64?,
        outputDirectory: URL,
        onFileCreated: @escaping @Sendable (URL) -> Void,
        onEvent: EventHandler?
    ) async throws -> USMDemuxResult {
        let totalSize = (try? usmURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let throttler = ProgressThrottler()
        let loc = localization

        onEvent?(.stageStart(stage: EngineStage.demux.rawValue, total: totalSize, unit: "bytes"))
        defer { onEvent?(.stageEnd(stage: EngineStage.demux.rawValue)) }

        return try await Task.detached(priority: .userInitiated) {
            let demuxer = USMDemuxer(fileURL: usmURL, key: key, nonce: nonce)
            return try demuxer.demux(
                to: outputDirectory,
                onFileCreated: onFileCreated,
                onUnknownSignature: { sig in
                    let printable = String(decoding: sig, as: UTF8.self)
                    onEvent?(.log(
                        level: .warning,
                        message: loc.cli("USM_UNKNOWN_SIGNATURE", values: ["signature": printable])
                    ))
                },
                onProgress: { processed, total in
                    if throttler.shouldEmit(current: processed, total: total) {
                        onEvent?(.progress(stage: EngineStage.demux.rawValue, current: processed, total: total))
                    }
                }
            )
        }.value
    }

    private func runCrackForSingleFile(
        usmURL: URL,
        persistRecoveredKey: Bool,
        onEvent: EventHandler?
    ) async throws -> (key: DecryptionKey?, reason: String?) {
        let fileName = usmURL.lastPathComponent
        let stem = usmURL.deletingPathExtension().lastPathComponent
        let totalSize = (try? usmURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let throttler = ProgressThrottler()

        onEvent?(.log(level: .info, message: localization.cli("CRACK_STARTED", values: ["name": fileName])))
        onEvent?(.stageStart(stage: EngineStage.crack.rawValue, total: totalSize, unit: "bytes"))
        defer { onEvent?(.stageEnd(stage: EngineStage.crack.rawValue)) }

        let crackResult = try await Task.detached(priority: .userInitiated) {
            try USMKeyCracker.crackKey(at: usmURL) { processed, total in
                if throttler.shouldEmit(current: processed, total: total) {
                    onEvent?(.progress(stage: EngineStage.crack.rawValue, current: processed, total: total))
                }
            }
        }.value

        switch crackResult {
        case .recovered(let key, let blocks):
            let videoKey = DecryptionKey.videoKey(fromCombined: key.combined, stem: stem)
            onEvent?(.log(
                level: .info,
                message: localization.cli("CRACK_RECOVERED", values: ["blocks": String(blocks)])
            ))
            onEvent?(.log(level: .info, message: "\(fileName): videoKey=\(videoKey)"))
            if persistRecoveredKey {
                _ = try? recoveredKeysStore.add(stem: stem, videoKey: videoKey)
            }
            onEvent?(.crack(CrackFileResult(
                file: fileName,
                stem: stem,
                combinedKey: key.combined,
                videoKey: videoKey,
                reason: nil
            )))
            return (key, nil)

        case .declined(let declineReason):
            let reasonText = formatDeclineReason(declineReason)
            onEvent?(.log(
                level: .warning,
                message: localization.cli("CRACK_DECLINED", values: [
                    "name": fileName,
                    "reason": reasonText,
                ])
            ))
            onEvent?(.crack(CrackFileResult(
                file: fileName,
                stem: stem,
                combinedKey: nil,
                videoKey: nil,
                reason: reasonText
            )))
            return (nil, reasonText)
        }
    }

    private func formatDeclineReason(_ reason: CrackDeclineReason) -> String {
        switch reason {
        case .streamCipherNotCrackable:
            localization.cli("CRACK_STREAM_CIPHER")
        case .noIVFVideoStream:
            localization.cli("CRACK_NO_VIDEO")
        case .insufficientEncryptedVideo(let bytes):
            localization.cli("CRACK_TOO_LITTLE_VIDEO", values: ["size": String(bytes)])
        case .singleDistinctPayload:
            localization.cli("CRACK_ONE_PAYLOAD")
        case .halvesDisagreed(let sampledBytes):
            localization.cli("CRACK_HALVES_DISAGREE", values: ["size": String(sampledBytes)])
        }
    }

    private func processSubtitles(
        stem: String,
        outputDirectory: URL,
        onEvent: EventHandler?
    ) -> [URL] {
        var found: [(url: URL, lang: SubtitleLanguage)] = []
        for lang in SubtitleLanguage.allCases {
            if let path = SubtitleSyncManager.localSubtitlePath(in: paths, stem: stem, language: lang) {
                found.append((path, lang))
            }
        }

        onEvent?(.log(
            level: .info,
            message: localization.cli("FOUND_SUBTITLES", values: ["count": String(found.count)])
        ))

        var assURLs: [URL] = []
        var emptyNames: [String] = []
        for (srtURL, lang) in found {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: srtURL.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if size == 0 {
                    emptyNames.append(lang.nativeDisplayName)
                    continue
                }
                if let assURL = try ASSConverter.convertFile(
                    srtURL: srtURL,
                    language: lang,
                    outputDirectory: outputDirectory
                ) {
                    assURLs.append(assURL)
                } else {
                    onEvent?(.log(
                        level: .warning,
                        message: localization.cli("SUBTITLE_FORMAT_INVALID", values: ["name": srtURL.lastPathComponent])
                    ))
                }
            } catch {
                onEvent?(.log(
                    level: .error,
                    message: localization.cli("PROCESS_FAILED", values: [
                        "name": srtURL.lastPathComponent,
                        "error": error.localizedDescription,
                    ])
                ))
            }
        }

        if !emptyNames.isEmpty {
            onEvent?(.log(
                level: .info,
                message: localization.cli("SUBTITLES_EMPTY", values: ["languages": emptyNames.joined(separator: ", ")])
            ))
        }
        return assURLs
    }

    private func attemptFullVideoEncode(
        videoURL: URL,
        partialMKV: URL,
        audioURLs: [URL],
        subtitleURLs: [URL],
        fontURLs: [URL],
        fontSubsets: [URL],
        cardJob: CardOverlayJob?,
        options: RunOptions,
        onEvent: EventHandler?
    ) async throws -> EncodeOutcome {
        let stem = videoURL.deletingPathExtension().lastPathComponent
        var burnedSubtitle: URL?
        if options.hardSub {
            let byLang = Dictionary(uniqueKeysWithValues: subtitleURLs.map { (MatroskaMuxer.trackCode(for: $0), $0) })
            if let matched = byLang[options.defaultSubtitle.rawValue] {
                burnedSubtitle = matched
                onEvent?(.log(
                    level: .info,
                    message: localization.cli("HARD_SUB_BURNING", values: ["name": matched.lastPathComponent])
                ))
            } else {
                onEvent?(.log(
                    level: .warning,
                    message: localization.cli("HARD_SUB_MISSING", values: [
                        "language": options.defaultSubtitle.rawValue,
                        "stem": stem,
                    ])
                ))
            }
        }

        guard options.applyRestoration || options.upscaleHeight != nil || burnedSubtitle != nil else {
            return .notRequested
        }

        do {
            let resolvedFFmpeg = try ffmpegRunner.resolveFFmpegURL()
            let supportsTimestampScale = try await ffmpegRunner.supportsMatroskaTimestampScale(ffmpegURL: resolvedFFmpeg)
            let videoFilter = burnedSubtitle.map { VideoEncoder.subtitleFilter(subtitleURL: $0, fontURLs: fontURLs) }
            let softSubtitles = burnedSubtitle != nil ? [] : subtitleURLs
            let codecArgs = VideoEncoder.codecArguments(options: options, videoFilter: videoFilter)
            let muxArgs = MatroskaMuxer.buildMuxArguments(
                outputURL: partialMKV,
                codecArgs: codecArgs,
                audioURLs: audioURLs,
                subtitleURLs: softSubtitles,
                fontURLs: fontSubsets,
                defaultAudio: options.defaultAudio,
                defaultSubtitle: options.defaultSubtitle,
                supportsTimestampScale: supportsTimestampScale
            )

            let throttler = ProgressThrottler()
            let needsFrameProcessor = options.applyRestoration || options.upscaleHeight != nil || cardJob != nil

            if options.encoderMode == .videoToolboxFast {
                let effectiveProcessor: any VideoFrameProcessing
                let request: VideoProcessingRequest
                if needsFrameProcessor {
                    guard let processor = videoProcessor else {
                        throw EngineError.gpuProcessorUnavailable(
                            reason: "No VideoFrameProcessing backend is registered for restoration/upscaling."
                        )
                    }
                    if let videoFilter {
                        effectiveProcessor = FFmpegSubtitleFilterProcessor(
                            upstream: processor,
                            videoFilter: videoFilter,
                            ffmpegRunner: ffmpegRunner
                        )
                    } else {
                        effectiveProcessor = processor
                    }
                    request = VideoProcessingRequest(
                        sourceVideoURL: videoURL,
                        applyRestoration: options.applyRestoration || cardJob != nil,
                        upscaleHeight: options.upscaleHeight,
                        upscaleModel: options.upscaleModel,
                        chromaUpscaleMode: options.chromaUpscaleMode,
                        upscalePrecision: options.upscalePrecision,
                        frameRange: nil,
                        cardOverlay: cardJob
                    )
                } else if let videoFilter {
                    effectiveProcessor = FFmpegHardSubFrameProcessor(
                        videoFilter: videoFilter,
                        ffmpegRunner: ffmpegRunner
                    )
                    request = VideoProcessingRequest(
                        sourceVideoURL: videoURL,
                        applyRestoration: false,
                        upscaleHeight: nil,
                        upscaleModel: options.upscaleModel,
                        chromaUpscaleMode: options.chromaUpscaleMode,
                        upscalePrecision: options.upscalePrecision,
                        frameRange: nil,
                        cardOverlay: nil
                    )
                } else {
                    throw EngineError.videoToolboxFailed(
                        "VideoToolbox encode requested without restoration, upscaling, or subtitle burn-in."
                    )
                }

                let stageStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
                defer {
                    if stageStarted.withLock({ $0 }) {
                        onEvent?(.stageEnd(stage: EngineStage.ffmpeg.rawValue))
                    }
                }
                let vtEncoder = VideoToolboxEncoder(ffmpegRunner: ffmpegRunner)
                try await vtEncoder.encodeWithProcessor(
                    request: request,
                    processor: effectiveProcessor,
                    crf: options.effectiveCRF,
                    partialOutputURL: partialMKV,
                    audioURLs: audioURLs,
                    subtitleURLs: softSubtitles,
                    fontURLs: fontSubsets,
                    defaultAudio: options.defaultAudio,
                    defaultSubtitle: options.defaultSubtitle,
                    supportsTimestampScale: supportsTimestampScale,
                    ffmpegURL: resolvedFFmpeg,
                    onStageStart: { total in
                        stageStarted.withLock { $0 = true }
                        onEvent?(.stageStart(stage: EngineStage.ffmpeg.rawValue, total: total, unit: "frames"))
                    },
                    onProgress: { current, total in
                        if throttler.shouldEmit(current: current, total: total) {
                            onEvent?(.progress(stage: EngineStage.ffmpeg.rawValue, current: current, total: total))
                        }
                    },
                    onLog: { level, message in
                        onEvent?(.log(level: level, message: message))
                    }
                )
            } else if needsFrameProcessor {
                guard let processor = videoProcessor else {
                    throw EngineError.gpuProcessorUnavailable(
                        reason: "No VideoFrameProcessing backend is registered for restoration/upscaling."
                    )
                }
                let request = VideoProcessingRequest(
                    sourceVideoURL: videoURL,
                    applyRestoration: options.applyRestoration || cardJob != nil,
                    upscaleHeight: options.upscaleHeight,
                    upscaleModel: options.upscaleModel,
                    chromaUpscaleMode: options.chromaUpscaleMode,
                    upscalePrecision: options.upscalePrecision,
                    frameRange: nil,
                    cardOverlay: cardJob
                )
                let stageStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
                defer {
                    if stageStarted.withLock({ $0 }) {
                        onEvent?(.stageEnd(stage: EngineStage.ffmpeg.rawValue))
                    }
                }
                try await videoEncoder.encodeWithProcessor(
                    request: request,
                    processor: processor,
                    muxArguments: muxArgs,
                    ffmpegURL: resolvedFFmpeg,
                    onStageStart: { total in
                        stageStarted.withLock { $0 = true }
                        onEvent?(.stageStart(stage: EngineStage.ffmpeg.rawValue, total: total, unit: "frames"))
                    },
                    onProgress: { current, total in
                        if throttler.shouldEmit(current: current, total: total) {
                            onEvent?(.progress(stage: EngineStage.ffmpeg.rawValue, current: current, total: total))
                        }
                    },
                    onLog: { level, message in
                        onEvent?(.log(level: level, message: message))
                    }
                )
            } else {
                let totalFrames = Int64((try? IVFContainer(contentsOf: videoURL).packets.count) ?? 0)
                onEvent?(.stageStart(stage: EngineStage.ffmpeg.rawValue, total: totalFrames, unit: "frames"))
                defer { onEvent?(.stageEnd(stage: EngineStage.ffmpeg.rawValue)) }
                try await videoEncoder.encodeDirectly(
                    sourceVideoURL: videoURL,
                    totalFrames: totalFrames,
                    muxArguments: muxArgs,
                    ffmpegURL: resolvedFFmpeg,
                    onProgress: { current, total in
                        if throttler.shouldEmit(current: current, total: total) {
                            onEvent?(.progress(stage: EngineStage.ffmpeg.rawValue, current: current, total: total))
                        }
                    },
                    onLog: { level, message in
                        onEvent?(.log(level: level, message: message))
                    }
                )
            }

            return .succeeded
        } catch is CancellationError {
            throw CancellationError()
        } catch EngineError.skippedOnRequest {
            throw EngineError.skippedOnRequest
        } catch {
            onEvent?(.log(level: .warning, message: error.localizedDescription))
            if cardJob != nil {
                onEvent?(.log(
                    level: .warning,
                    message: localization.cli("ENCODE_FALLBACK_CARD", values: ["stem": stem])
                ))
            } else {
                onEvent?(.log(
                    level: .warning,
                    message: localization.cli("ENCODE_FALLBACK", values: ["stem": stem])
                ))
            }
            return .failed
        }
    }

    private func cleanupIntermediates(
        _ createdFiles: [URL],
        perFileOutputDirectory: URL,
        onEvent: EventHandler?
    ) {
        let fm = FileManager.default
        for file in createdFiles {
            guard fm.fileExists(atPath: file.path) else { continue }
            do {
                try fm.removeItem(at: file)
            } catch {
                onEvent?(.log(
                    level: .error,
                    message: localization.cli("DELETE_FAILED", values: [
                        "name": file.lastPathComponent,
                        "error": error.localizedDescription,
                    ])
                ))
            }
        }

        let subsDir = perFileOutputDirectory.appendingPathComponent("subs", isDirectory: true)
        if fm.fileExists(atPath: subsDir.path) {
            do {
                try fm.removeItem(at: subsDir)
            } catch {
                onEvent?(.log(
                    level: .error,
                    message: localization.cli("DELETE_FAILED", values: [
                        "name": subsDir.lastPathComponent,
                        "error": error.localizedDescription,
                    ])
                ))
            }
        }

        // Remove per-file directory only if empty (e.g., flat output or cancelled before completion).
        if let contents = try? fm.contentsOfDirectory(atPath: perFileOutputDirectory.path), contents.isEmpty {
            try? fm.removeItem(at: perFileOutputDirectory)
        }
    }
}

/// Limits progress events to at most one per whole percentage point (always allowing 100%).
internal final class ProgressThrottler: Sendable {
    private let lastPercent = OSAllocatedUnfairLock<Int>(initialState: -1)

    func shouldEmit(current: Int64, total: Int64) -> Bool {
        let percent = total > 0 ? Int(min(max(current * 100 / total, 0), 100)) : 0
        return lastPercent.withLock { prev in
            if percent != prev {
                prev = percent
                return true
            }
            return false
        }
    }
}
