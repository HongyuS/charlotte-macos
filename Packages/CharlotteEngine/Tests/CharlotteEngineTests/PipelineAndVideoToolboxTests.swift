// SPDX-License-Identifier: GPL-3.0-only

@testable import CharlotteEngine
import CharlotteResources
import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
import VideoToolbox

private struct SyntheticTestError: Error, Sendable, Equatable {
    let message: String
}

/// Synthetic `VideoFrameProcessing` emitting deterministic 10-bit limited-range YUV420P10 frames
/// containing distinct per-frame moving luma gradients and saturated Cb/Cr color bars.
private struct Synthetic10BitColorBarProcessor: VideoFrameProcessing {
    let width: Int
    let height: Int
    let fpsNumerator: Int
    let fpsDenominator: Int
    let frames: [Data]
    let startFrameIndex: Int
    let failAtFrame: Int?
    let delayPerFrame: Duration?

    init(
        width: Int = 256,
        height: Int = 144,
        fpsNumerator: Int = 30,
        fpsDenominator: Int = 1,
        frameCount: Int = 15,
        startFrameIndex: Int = 0,
        failAtFrame: Int? = nil,
        delayPerFrame: Duration? = nil
    ) {
        self.width = width
        self.height = height
        self.fpsNumerator = fpsNumerator
        self.fpsDenominator = fpsDenominator
        self.startFrameIndex = startFrameIndex
        self.failAtFrame = failAtFrame
        self.delayPerFrame = delayPerFrame
        self.frames = (0..<frameCount).map { idx in
            Self.makeFrame(width: width, height: height, frameIndex: idx, totalFrames: frameCount)
        }
    }

    static func makeFrame(width: Int, height: Int, frameIndex: Int, totalFrames: Int) -> Data {
        let chromaW = width / 2
        let chromaH = height / 2
        let yCount = width * height
        let uvCount = chromaW * chromaH
        var samples = [UInt16](repeating: 0, count: yCount + 2 * uvCount)

        // Smooth moving horizontal+vertical 10-bit luma gradient in limited range [64, 940].
        let shift = (frameIndex * 12) % max(1, width)
        for y in 0..<height {
            let rowBase = y * width
            for x in 0..<width {
                let gx = Double((x + shift) % width) / Double(max(1, width - 1))
                let gy = Double(y) / Double(max(1, height - 1))
                let luma = 64.0 + (0.75 * gx + 0.25 * gy) * (940.0 - 64.0)
                samples[rowBase + x] = UInt16(min(max(Int(luma.rounded()), 64), 940)).littleEndian
            }
        }

        // Distinct vertical color bars in U (Cb) and V (Cr) limited range [128, 896],
        // intentionally asymmetric between U and V so any Cb/Cr swap immediately collapses PSNR!
        let barU: [UInt16] = [512, 200, 760, 320, 820, 180, 680, 440]
        let barV: [UInt16] = [512, 810, 240, 720, 210, 640, 300, 860]
        let uOffset = yCount
        let vOffset = yCount + uvCount
        let barCount = barU.count

        for y in 0..<chromaH {
            let rowBase = y * chromaW
            let vDrift = Int16((frameIndex * 4) % 48) - 24
            for x in 0..<chromaW {
                let bar = min(barCount - 1, (x * barCount) / max(1, chromaW))
                let uVal = UInt16(min(max(Int(barU[bar]) + Int(vDrift), 64), 960))
                let vVal = UInt16(min(max(Int(barV[bar]) - Int(vDrift), 64), 960))
                samples[uOffset + rowBase + x] = uVal.littleEndian
                samples[vOffset + rowBase + x] = vVal.littleEndian
            }
        }

        return samples.withUnsafeBytes { Data($0) }
    }

    func processVideo(
        request: VideoProcessingRequest,
        ffmpegURL: URL,
        onHeader: @escaping @Sendable (VideoStreamInfo) async throws -> Void,
        onFrame: @escaping @Sendable (_ frameIndex: Int, _ planarYUV: Data) async throws -> Void
    ) async throws {
        let info = VideoStreamInfo(
            width: width,
            height: height,
            fpsNumerator: fpsNumerator,
            fpsDenominator: fpsDenominator,
            frameCount: frames.count,
            pixelFormat: .yuv420p10le
        )
        try await onHeader(info)
        for (idx, frame) in frames.enumerated() {
            try Task.checkCancellation()
            if let failAtFrame, idx == failAtFrame {
                throw SyntheticTestError(message: "Simulated producer failure at frame \(idx)")
            }
            if let delayPerFrame {
                try await Task.sleep(for: delayPerFrame)
            }
            try await onFrame(startFrameIndex + idx, frame)
        }
    }
}

@Suite("BoundedAsyncChannel, Decoupled VideoEncoder & Native VideoToolboxEncoder")
struct PipelineAndVideoToolboxTests {
    // MARK: - Part 1: BoundedAsyncChannel Tests

    @Test(arguments: [1, 2, 4])
    func `BoundedAsyncChannel preserves strict FIFO ordering across async and blocking threads`(capacity: Int) async throws {
        let count = 200
        let channel = BoundedAsyncChannel<Int>(capacity: capacity)

        // 1. Async producer -> dedicated GCD blocking consumer.
        let receivedBox = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let consumerTask = Task<Void, any Error> {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        var items: [Int] = []
                        items.reserveCapacity(count)
                        while let item = try channel.receiveBlocking() {
                            #expect(channel.bufferedCount <= capacity)
                            items.append(item)
                        }
                        let snapshot = items
                        receivedBox.withLock { $0 = snapshot }
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        }

        for i in 0..<count {
            try await channel.send(i)
        }
        channel.finish()
        try await consumerTask.value
        #expect(receivedBox.withLock { $0 } == Array(0..<count))

        // Sending after finish must throw BoundedChannelError.closed.
        await #expect(throws: BoundedChannelError.closed) {
            try await channel.send(999)
        }
    }

    @Test
    func `BoundedAsyncChannel blocking producer to async consumer preserves FIFO and backpressure`() async throws {
        let count = 150
        let channel = BoundedAsyncChannel<Int>(capacity: 3)

        let producerTask = Task<Void, any Error> {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        for i in 0..<count {
                            try channel.sendBlocking(i)
                        }
                        channel.finish()
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        }

        var received: [Int] = []
        while let item = try await channel.receive() {
            received.append(item)
        }
        try await producerTask.value
        #expect(received == Array(0..<count))
    }

    @Test
    func `BoundedAsyncChannel fail and cancel immediately unblock waiting producers and clear buffer`() async throws {
        // 1. fail(_:) clears buffer and unblocks a suspended async producer immediately.
        let channel1 = BoundedAsyncChannel<Int>(capacity: 2)
        try await channel1.send(1)
        try await channel1.send(2)
        #expect(channel1.bufferedCount == 2)

        let blockedSend = Task {
            try await channel1.send(3)
        }
        try await Task.sleep(for: .milliseconds(25))
        let expectedErr = SyntheticTestError(message: "EPIPE boom")
        channel1.fail(expectedErr)

        await #expect(throws: expectedErr) {
            try await blockedSend.value
        }
        #expect(channel1.bufferedCount == 0)
        await #expect(throws: expectedErr) {
            _ = try await channel1.receive()
        }

        // 2. cancel() clears buffer and unblocks a blocked consumer immediately.
        let channel2 = BoundedAsyncChannel<Int>(capacity: 2)
        let blockedReceive = Task {
            try await channel2.receive()
        }
        try await Task.sleep(for: .milliseconds(25))
        channel2.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await blockedReceive.value
        }

        // 3. Swift Task.cancel() unblocks an individual suspended send without cancelling the channel.
        let channel3 = BoundedAsyncChannel<Int>(capacity: 1)
        try await channel3.send(10)
        let cancelledSend = Task {
            try await channel3.send(20)
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledSend.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelledSend.value
        }
        // Channel itself remains healthy and drains item 10.
        #expect(try await channel3.receive() == 10)
        channel3.finish()
        #expect(try await channel3.receive() == nil)
    }

    // MARK: - Part 1: Decoupled VideoEncoder Error & Cancellation Guarantees

    @Test
    func `VideoEncoder decoupled queue handles early ffmpeg exit without hanging and surfaces ffmpegFailed`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let encoder = VideoEncoder(ffmpegRunner: runner)
        let processor = Synthetic10BitColorBarProcessor(width: 64, height: 64, frameCount: 60)

        // Pass an intentionally invalid output codec so ffmpeg exits immediately with non-zero status
        // while the producer is pushing frames into the bounded queue.
        let badMuxArgs = ["-c:v", "nonexistent_codec_xyz", "-f", "matroska", dir.appendingPathComponent("bad.mkv").path]
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("unused.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        let thrown = await #expect(throws: EngineError.self) {
            try await encoder.encodeWithProcessor(
                request: req,
                processor: processor,
                muxArguments: badMuxArgs,
                ffmpegURL: ffmpegURL
            )
        }
        if case .ffmpegFailed(_, let exitCode, _) = thrown {
            #expect(exitCode != 0)
        } else {
            Issue.record("Expected EngineError.ffmpegFailed, got \(String(describing: thrown))")
        }
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `VideoEncoder decoupled queue surfaces producer error and reaps ffmpeg cleanly`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let encoder = VideoEncoder(ffmpegRunner: runner)
        let processor = Synthetic10BitColorBarProcessor(width: 64, height: 64, frameCount: 20, failAtFrame: 5)

        let outMKV = dir.appendingPathComponent("aborted.mkv")
        let codecArgs = VideoEncoder.x265EncodeArguments(crf: 28, preset: .ultrafast, x265Params: "", videoFilter: nil)
        let muxArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: outMKV,
            codecArgs: codecArgs,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: true
        )
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("unused.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        await #expect(throws: SyntheticTestError(message: "Simulated producer failure at frame 5")) {
            try await encoder.encodeWithProcessor(
                request: req,
                processor: processor,
                muxArguments: muxArgs,
                ffmpegURL: ffmpegURL
            )
        }
        #expect(runner.activeProcessCount == 0)
    }

    // MARK: - Part 2: Native macOS 27 VideoToolboxEncoder Quality & Integrity Verification

    @Test
    func `VideoToolboxEncoder ConstantQualityFactor calibration maps CRF smoothly with CRF 13 at 0.85`() {
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: 13.0) - 0.85) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: 0.0) - 0.95) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: 51.0) - 0.15) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: -10.0) - 0.95) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: 100.0) - 0.15) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: .nan) - 0.85) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: .infinity) - 0.85) < 0.0001)
        #expect(abs(VideoToolboxEncoder.constantQualityFactor(forCRF: -.infinity) - 0.85) < 0.0001)

        // Verify strict monotonicity across integer CRF 0...51.
        var prev: Float = 1.0
        for crf in 0...51 {
            let q = VideoToolboxEncoder.constantQualityFactor(forCRF: Double(crf))
            #expect(q >= 0.15 && q <= 0.95)
            #expect(q < prev)
            prev = q
        }
    }

    @Test
    func `VideoToolboxEncoder sanitizedConsistentQualityPreset strips VBV and bitrate caps while preserving LookAheadFrames`() {
        let rawPreset: NSDictionary = [
            kVTCompressionPropertyKey_ConstantQualityFactor as String: NSNumber(value: 0.5),
            kVTCompressionPropertyKey_SuggestedLookAheadFrameCount as String: NSNumber(value: 8),
            kVTCompressionPropertyKey_VBVMaxBitRate as String: NSNumber(value: 30_000_000),
            kVTCompressionPropertyKey_VBVBufferDuration as String: NSNumber(value: 4.0),
            kVTCompressionPropertyKey_VBVInitialDelayPercentage as String: NSNumber(value: 90.0),
            kVTCompressionPropertyKey_AverageBitRate as String: NSNumber(value: 15_000_000),
            kVTCompressionPropertyKey_DataRateLimits as String: [NSNumber(value: 2_000_000), NSNumber(value: 1.0)],
            kVTCompressionPropertyKey_VariableBitRate as String: NSNumber(value: 20_000_000),
            kVTCompressionPropertyKey_ConstantBitRate as String: NSNumber(value: 10_000_000),
            "CustomNonCappingHint": NSNumber(value: true),
        ]

        let sanitized = VideoToolboxEncoder.sanitizedConsistentQualityPreset(rawPreset)

        // All bitrate- and VBV-capping keys must be stripped.
        #expect(sanitized[kVTCompressionPropertyKey_VBVMaxBitRate as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_VBVBufferDuration as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_VBVInitialDelayPercentage as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_AverageBitRate as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_DataRateLimits as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_VariableBitRate as String] == nil)
        #expect(sanitized[kVTCompressionPropertyKey_ConstantBitRate as String] == nil)

        // Beneficial non-capping quality keys must remain intact.
        #expect((sanitized[kVTCompressionPropertyKey_SuggestedLookAheadFrameCount as String] as? NSNumber)?.intValue == 8)
        let presetCQF = (sanitized[kVTCompressionPropertyKey_ConstantQualityFactor as String] as? NSNumber)?.doubleValue ?? -1
        #expect(abs(presetCQF - 0.5) < 0.0001)
        #expect((sanitized["CustomNonCappingHint"] as? NSNumber)?.boolValue == true)
    }

    @Test
    func `VideoToolboxEncoder live 4K VTCompressionSession leaves VBVMaxBitRate uncapped and retains LookAheadFrames`() throws {
        let qualityFactor = VideoToolboxEncoder.constantQualityFactor(forCRF: 13.0)
        let logs = OSAllocatedUnfairLock<[String]>(initialState: [])
        let session = try VideoToolboxEncoder.createCompressionSession(
            width: 3840,
            height: 2160,
            fpsNumerator: 30,
            fpsDenominator: 1,
            qualityFactor: qualityFactor,
            onLog: { _, msg in
                logs.withLock { $0.append(msg) }
            }
        )
        defer { VTCompressionSessionInvalidate(session) }

        // VBVMaxBitRate must NEVER be capped at 30_000_000 (0 or nil means uncapped/unset).
        if let vbvMax = VideoToolboxEncoder.copySessionProperty(session, key: kVTCompressionPropertyKey_VBVMaxBitRate) as? NSNumber {
            #expect(vbvMax.intValue == 0, "Expected uncapped VBVMaxBitRate (0), got \(vbvMax.intValue)")
        }
        // DataRateLimits must remain unset (nil or empty array on macOS 27 VTCompressionSession).
        if let limits = VideoToolboxEncoder.copySessionProperty(session, key: kVTCompressionPropertyKey_DataRateLimits) as? NSArray {
            #expect(limits.count == 0, "Expected empty DataRateLimits, got \(limits)")
        }

        let hostSupportsConsistentQuality = Self.hostAdvertisesConsistentQualityPreset(width: 3840, height: 2160)
        let recordedLogs = logs.withLock { $0 }
        let initLog = try #require(
            recordedLogs.first { $0.contains("VideoToolbox HEVC Main10 initialized") },
            "Expected VideoToolbox initialization log, got: \(recordedLogs)"
        )

        if hostSupportsConsistentQuality {
            let lookAhead = (VideoToolboxEncoder.copySessionProperty(
                session,
                key: kVTCompressionPropertyKey_SuggestedLookAheadFrameCount
            ) as? NSNumber)?.intValue
            #expect(lookAhead == 8, "Expected LookAheadFrames=8 from sanitized ConsistentQuality preset, got \(String(describing: lookAhead))")

            let appliedCQF = (VideoToolboxEncoder.copySessionProperty(
                session,
                key: kVTCompressionPropertyKey_ConstantQualityFactor
            ) as? NSNumber)?.floatValue ?? -1
            #expect(abs(appliedCQF - 0.85) < 0.001, "Expected ConstantQualityFactor=0.85, got \(appliedCQF)")
            #expect(initLog.contains("preset=ConsistentQuality(uncapped)"))
            #expect(initLog.contains("ConstantQualityFactor=0.85"))
        } else {
            let appliedQuality = (VideoToolboxEncoder.copySessionProperty(
                session,
                key: kVTCompressionPropertyKey_Quality
            ) as? NSNumber)?.floatValue ?? -1
            #expect(abs(appliedQuality - 0.85) < 0.001, "Expected fallback Quality=0.85, got \(appliedQuality)")
            #expect(initLog.contains("preset=default"))
            #expect(initLog.contains("Quality=0.85"))
        }
    }

    @Test
    func `VideoToolboxEncoder Main10 HEVC round-trip preserves exact frame count, color tags, timestamps, and >40 dB Y/U/V PSNR`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let width = 256
        let height = 144
        let frameCount = 15
        let processor = Synthetic10BitColorBarProcessor(
            width: width,
            height: height,
            fpsNumerator: 30,
            fpsDenominator: 1,
            frameCount: frameCount
        )

        let runner = FFmpegRunner()
        let vtEncoder = VideoToolboxEncoder(ffmpegRunner: runner)
        let outMKV = dir.appendingPathComponent("vt_roundtrip.mkv")
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("synthetic.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        let progressFrames = OSAllocatedUnfairLock<[Int64]>(initialState: [])
        let logs = OSAllocatedUnfairLock<[String]>(initialState: [])
        let supportsTS = try await runner.supportsMatroskaTimestampScale(ffmpegURL: ffmpegURL)

        try await vtEncoder.encodeWithProcessor(
            request: req,
            processor: processor,
            crf: 13.0,
            partialOutputURL: outMKV,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: supportsTS,
            ffmpegURL: ffmpegURL,
            onProgress: { current, _ in
                progressFrames.withLock { $0.append(current) }
            },
            onLog: { _, msg in
                logs.withLock { $0.append(msg) }
            }
        )

        #expect(FileManager.default.fileExists(atPath: outMKV.path))
        // Confirm no stray temporary .mov files remain in the output directory.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".mov") }
        #expect(leftovers.isEmpty)
        #expect(progressFrames.withLock { $0.last } == Int64(frameCount))

        // Confirm macOS 27 uncapped ConsistentQuality preset & ConstantQualityFactor=0.85 were active
        // whenever the current host's HEVC encoder actually advertises kVTCompressionPreset_ConsistentQuality
        // (while allowing clean Quality=0.85 fallback on paravirtualized VM runners or software encoders
        // that omit ConsistentQuality from SupportedPresetDictionaries).
        let recordedLogs = logs.withLock { $0 }
        let initLog = try #require(
            recordedLogs.first { $0.contains("VideoToolbox HEVC Main10 initialized") },
            "Expected VideoToolbox initialization log, got: \(recordedLogs)"
        )
        let hostSupportsConsistentQuality = Self.hostAdvertisesConsistentQualityPreset(width: width, height: height)
        if hostSupportsConsistentQuality {
            #expect(
                initLog.contains("preset=ConsistentQuality(uncapped)"),
                "Expected uncapped ConsistentQuality preset when advertised by host, got: \(initLog)"
            )
            #expect(
                initLog.contains("ConstantQualityFactor=0.85"),
                "Expected ConstantQualityFactor=0.85 when ConsistentQuality is supported, got: \(initLog)"
            )
            #expect(
                !recordedLogs.contains { $0.contains("falling back") },
                "Unexpected ConstantQualityFactor fallback when ConsistentQuality is advertised: \(recordedLogs)"
            )
        } else {
            #expect(
                initLog.contains("preset=default"),
                "Expected preset=default when host does not advertise ConsistentQuality, got: \(initLog)"
            )
            #expect(
                initLog.contains("Quality=0.85"),
                "Expected Quality=0.85 fallback when ConsistentQuality is unavailable, got: \(initLog)"
            )
        }

        // 1. Inspect stream codec, Main 10 profile, exact color tags, and per-frame decoded timestamps via ffmpeg.
        let probeResult = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-debug_ts", "-i", outMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probeResult.exitCode == 0)
        let probeStderr = probeResult.stderrText
        #expect(probeStderr.contains("hevc (Main 10)"), "Expected hevc (Main 10) in ffmpeg probe:\n\(probeStderr)")
        #expect(
            probeStderr.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"),
            "Expected yuv420p10le(tv, smpte170m/bt709/bt709) in ffmpeg probe:\n\(probeStderr)"
        )

        // 2. Verify exact frame count and strictly monotonic PTS timestamps from decoder output.
        let ptsTimes = Self.extractDecodedPTSTimes(from: probeStderr)
        try #require(ptsTimes.count == frameCount, "Expected \(frameCount) decoded frames, got \(ptsTimes.count)\n\(probeStderr)")
        #expect(abs(ptsTimes[0]) < 0.002)
        for i in 1..<ptsTimes.count {
            #expect(ptsTimes[i] > ptsTimes[i - 1], "Timestamps must be strictly monotonic: \(ptsTimes)")
        }

        // 3. Decode back to raw yuv420p10le and verify > 40 dB PSNR independently on Y, U, and V!
        //    Any P010 MSB/LSB shift bug (missing << 6), Cb/Cr swap, or row stride bug immediately
        //    destroys PSNR down to ~5-15 dB.
        let decodedRawURL = dir.appendingPathComponent("decoded.yuv")
        try await runner.runFFmpeg(
            arguments: [
                "-i", outMKV.path,
                "-fps_mode", "passthrough",
                "-f", "rawvideo",
                "-pix_fmt", "yuv420p10le",
                decodedRawURL.path,
            ],
            errorContext: "Decode VideoToolbox MKV back to yuv420p10le",
            ffmpegURL: ffmpegURL
        )

        let decodedData = try Data(contentsOf: decodedRawURL)
        let frameBytes = VideoPixelFormat.yuv420p10le.frameByteCount(width: width, height: height)
        try #require(decodedData.count == frameBytes * frameCount)

        var minYPSNR = Double.infinity
        var minUPSNR = Double.infinity
        var minVPSNR = Double.infinity

        for idx in 0..<frameCount {
            let refFrame = processor.frames[idx]
            let decFrame = decodedData.subdata(in: (idx * frameBytes)..<((idx + 1) * frameBytes))
            let (yPSNR, uPSNR, vPSNR) = Self.compute10BitPlanePSNR(
                reference: refFrame,
                decoded: decFrame,
                width: width,
                height: height
            )
            minYPSNR = min(minYPSNR, yPSNR)
            minUPSNR = min(minUPSNR, uPSNR)
            minVPSNR = min(minVPSNR, vPSNR)
        }

        #expect(minYPSNR > 40.0, "Minimum Y-PSNR \(minYPSNR) dB must exceed 40 dB")
        #expect(minUPSNR > 40.0, "Minimum U-PSNR \(minUPSNR) dB must exceed 40 dB")
        #expect(minVPSNR > 40.0, "Minimum V-PSNR \(minVPSNR) dB must exceed 40 dB")
    }

    @Test
    func `VideoEncoder decoupled queue preserves strict FIFO order and >40 dB PSNR into libx265 Main10`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let width = 256
        let height = 144
        let frameCount = 15
        let processor = Synthetic10BitColorBarProcessor(width: width, height: height, frameCount: frameCount)
        let runner = FFmpegRunner()
        let encoder = VideoEncoder(ffmpegRunner: runner)
        let outMKV = dir.appendingPathComponent("x265_fifo.mkv")
        let codecArgs = VideoEncoder.x265EncodeArguments(crf: 13.0, preset: .ultrafast, x265Params: "", videoFilter: nil)
        let muxArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: outMKV,
            codecArgs: codecArgs,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: true
        )
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("synthetic.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        try await encoder.encodeWithProcessor(
            request: req,
            processor: processor,
            muxArguments: muxArgs,
            ffmpegURL: ffmpegURL,
            frameQueueCapacity: 4
        )
        #expect(runner.activeProcessCount == 0)

        let decodedRawURL = dir.appendingPathComponent("x265_decoded.yuv")
        try await runner.runFFmpeg(
            arguments: [
                "-i", outMKV.path,
                "-fps_mode", "passthrough",
                "-f", "rawvideo",
                "-pix_fmt", "yuv420p10le",
                decodedRawURL.path,
            ],
            errorContext: "Decode libx265 MKV back to yuv420p10le",
            ffmpegURL: ffmpegURL
        )
        let decodedData = try Data(contentsOf: decodedRawURL)
        let frameBytes = VideoPixelFormat.yuv420p10le.frameByteCount(width: width, height: height)
        try #require(decodedData.count == frameBytes * frameCount)

        for idx in 0..<frameCount {
            let refFrame = processor.frames[idx]
            let decFrame = decodedData.subdata(in: (idx * frameBytes)..<((idx + 1) * frameBytes))
            let (yPSNR, uPSNR, vPSNR) = Self.compute10BitPlanePSNR(
                reference: refFrame,
                decoded: decFrame,
                width: width,
                height: height
            )
            #expect(yPSNR > 40.0, "Frame \(idx) Y-PSNR \(yPSNR) dB must exceed 40 dB (FIFO integrity)")
            #expect(uPSNR > 40.0, "Frame \(idx) U-PSNR \(uPSNR) dB must exceed 40 dB (FIFO integrity)")
            #expect(vPSNR > 40.0, "Frame \(idx) V-PSNR \(vPSNR) dB must exceed 40 dB (FIFO integrity)")
        }
    }

    @Test
    func `VideoEncoder decoupled queue cancels cleanly mid-encode and leaves zero ffmpeg orphans`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let encoder = VideoEncoder(ffmpegRunner: runner)
        let processor = Synthetic10BitColorBarProcessor(
            width: 128,
            height: 128,
            frameCount: 200,
            delayPerFrame: .milliseconds(25)
        )
        let outMKV = dir.appendingPathComponent("x265_cancelled.mkv")
        let codecArgs = VideoEncoder.x265EncodeArguments(crf: 18, preset: .ultrafast, x265Params: "", videoFilter: nil)
        let muxArgs = MatroskaMuxer.buildMuxArguments(
            outputURL: outMKV,
            codecArgs: codecArgs,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: true
        )
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("synthetic.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        let task = Task {
            try await encoder.encodeWithProcessor(
                request: req,
                processor: processor,
                muxArguments: muxArgs,
                ffmpegURL: ffmpegURL
            )
        }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `VideoToolboxEncoder cancellation aborts cleanly and deletes temporary mov`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = FFmpegRunner()
        let vtEncoder = VideoToolboxEncoder(ffmpegRunner: runner)
        let processor = Synthetic10BitColorBarProcessor(
            width: 128,
            height: 128,
            frameCount: 120,
            delayPerFrame: .milliseconds(25)
        )
        let outMKV = dir.appendingPathComponent("cancelled.mkv")
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("synthetic.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        let task = Task {
            try await vtEncoder.encodeWithProcessor(
                request: req,
                processor: processor,
                crf: 18.0,
                partialOutputURL: outMKV,
                audioURLs: [],
                subtitleURLs: [],
                fontURLs: [],
                defaultAudio: .ja,
                defaultSubtitle: .en,
                supportsTimestampScale: true,
                ffmpegURL: ffmpegURL
            )
        }

        try await Task.sleep(for: .milliseconds(120))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".mov") }
        #expect(leftovers.isEmpty)
    }

    // MARK: - Part 3: 4-Stage Concurrent CharlotteGPUVideoProcessor Pipeline Verification

    @Test
    func `CharlotteGPUVideoProcessor 4-stage pipeline executes Decode + Restore + ArtCNN Upscale + VideoToolbox Main10 deterministically`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a real 8-frame 128x72 VP9 IVF clip with frame-varying gradients.
        let srcW = 128
        let srcH = 72
        let frameCount = 8
        let ivfURL = try await makeSyntheticVP9IVF(
            in: dir,
            width: srcW,
            height: srcH,
            frameCount: frameCount,
            ffmpegURL: ffmpegURL
        )

        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))
        let modelURL = ArtCNNModelLocator(
            environment: [:],
            bundleResourceURL: nil,
            executableURL: nil,
            workingDirectoryURL: Self.repoRootURL()
        ).locate()
        let processor = try CharlotteGPUVideoProcessor(modelURL: modelURL, ffmpegRunner: runner)

        // 1. Restoration + ArtCNN 2x Upscale (128x72 -> 256x144) when model weights are present,
        //    else Restoration at 128x72. Verify deterministic byte-exact output across two independent runs!
        let upscaleTarget: Int? = (modelURL != nil) ? (srcH * 2) : nil
        let expectedOutW = upscaleTarget != nil ? srcW * 2 : srcW
        let expectedOutH = upscaleTarget ?? srcH

        let req = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: true,
            upscaleHeight: upscaleTarget,
            upscalePrecision: .fp32
        )

        func collectFrames() async throws -> (VideoStreamInfo, [Data]) {
            let headerBox = OSAllocatedUnfairLock<VideoStreamInfo?>(initialState: nil)
            let framesBox = OSAllocatedUnfairLock<[(Int, Data)]>(initialState: [])
            try await processor.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { info in headerBox.withLock { $0 = info } },
                onFrame: { idx, data in framesBox.withLock { $0.append((idx, data)) } }
            )
            let info = try #require(headerBox.withLock { $0 })
            let pairs = framesBox.withLock { $0 }
            #expect(pairs.map(\.0) == Array(0..<frameCount), "4-stage pipeline must emit frames in strict 0..<N order")
            return (info, pairs.map(\.1))
        }

        let (info1, run1Frames) = try await collectFrames()
        let (info2, run2Frames) = try await collectFrames()
        #expect(info1 == info2)
        #expect(info1.width == expectedOutW)
        #expect(info1.height == expectedOutH)
        #expect(info1.frameCount == frameCount)
        #expect(info1.pixelFormat == .yuv420p10le)
        #expect(run1Frames == run2Frames, "4-stage overlapped pipeline must be 100% bit-deterministic across runs")
        #expect(runner.activeProcessCount == 0)

        // 2. Partial frameRange slicing (frames 2..<6) must emit exact matching frames and reap decoder cleanly.
        let sliceReq = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: true,
            upscaleHeight: upscaleTarget,
            upscalePrecision: .fp32,
            frameRange: 2..<6
        )
        let slicedBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
        try await processor.processVideo(
            request: sliceReq,
            ffmpegURL: ffmpegURL,
            onHeader: { info in #expect(info.frameCount == 4) },
            onFrame: { _, data in slicedBox.withLock { $0.append(data) } }
        )
        #expect(slicedBox.withLock { $0 } == Array(run1Frames[2..<6]))
        #expect(runner.activeProcessCount == 0)

        // 3. Full 4-stage pipeline chained directly into VideoToolboxEncoder -> Matroska MKV!
        let outMKV = dir.appendingPathComponent("four_stage_vt.mkv")
        let vtEncoder = VideoToolboxEncoder(ffmpegRunner: runner)
        let supportsTS = try await runner.supportsMatroskaTimestampScale(ffmpegURL: ffmpegURL)
        try await vtEncoder.encodeWithProcessor(
            request: req,
            processor: processor,
            crf: 13.0,
            partialOutputURL: outMKV,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: supportsTS,
            ffmpegURL: ffmpegURL
        )
        #expect(FileManager.default.fileExists(atPath: outMKV.path))
        #expect(runner.activeProcessCount == 0)

        let probe = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-debug_ts", "-i", outMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probe.exitCode == 0)
        #expect(probe.stderrText.contains("hevc (Main 10)"))
        #expect(probe.stderrText.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"))
        #expect(probe.stderrText.contains("\(expectedOutW)x\(expectedOutH)"))
        #expect(Self.extractDecodedPTSTimes(from: probe.stderrText).count == frameCount)
    }

    @Test
    func `CharlotteGPUVideoProcessor 4-stage pipeline cancels cleanly mid-flight and leaves zero orphan decoders`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ivfURL = try await makeSyntheticVP9IVF(
            in: dir,
            width: 128,
            height: 72,
            frameCount: 40,
            ffmpegURL: ffmpegURL
        )
        let runner = FFmpegRunner(
            locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]),
            terminationGracePeriod: 0.25
        )
        let processor = try CharlotteGPUVideoProcessor(modelURL: nil, ffmpegRunner: runner)
        let req = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: true,
            upscaleHeight: nil
        )

        let task = Task {
            try await processor.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { _ in },
                onFrame: { _, _ in
                    try await Task.sleep(for: .milliseconds(40))
                }
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `CharlotteGPUVideoProcessor strictly bypasses all ArtCNN neural networks at 1080p and runs R16F96 + Chroma CNN when upscaling`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ivfURL = try await makeSyntheticVP9IVF(
            in: dir,
            width: 128,
            height: 72,
            frameCount: 4,
            ffmpegURL: ffmpegURL
        )
        let runner = FFmpegRunner(locator: FFmpegLocator(environment: ["CHARLOTTE_FFMPEG": ffmpegURL.path]))

        // 1. Strict 1080p zero-NN invariant: inject invalid/non-existent model URLs and enable R16F96 + Chroma CNN
        //    with upscaleHeight == nil. Processing MUST succeed without ever touching any ONNX model!
        let bogusModelURL = dir.appendingPathComponent("does_not_exist_luma.onnx")
        let bogusChromaURL = dir.appendingPathComponent("does_not_exist_chroma.onnx")
        let bypassProcessor = try CharlotteGPUVideoProcessor(
            modelURL: bogusModelURL,
            chromaModelURL: bogusChromaURL,
            ffmpegRunner: runner
        )
        let nonUpscaleReq = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: true,
            upscaleHeight: nil,
            upscaleModel: .r16f96,
            chromaUpscaleMode: .artcnnR8F64Chroma,
            upscalePrecision: .fp32
        )
        let emittedAtSource = OSAllocatedUnfairLock<Int>(initialState: 0)
        try await bypassProcessor.processVideo(
            request: nonUpscaleReq,
            ffmpegURL: ffmpegURL,
            onHeader: { info in
                #expect(info.width == 128)
                #expect(info.height == 72)
            },
            onFrame: { _, _ in
                emittedAtSource.withLock { $0 += 1 }
            }
        )
        #expect(emittedAtSource.withLock { $0 } == 4)

        // 2. Verify ArtCNNModelLocator locates all 3 bundled models and runs real R16F96 + R8F64_Chroma end-to-end.
        let locator = ArtCNNModelLocator(
            environment: [:],
            bundleResourceURL: nil,
            executableURL: nil,
            workingDirectoryURL: Self.repoRootURL()
        )
        #expect(locator.locate(model: .r8f64)?.lastPathComponent == "ArtCNN_R8F64.onnx")
        #expect(locator.locate(model: .r16f96)?.lastPathComponent == "ArtCNN_R16F96.onnx")
        #expect(locator.locateChromaModel()?.lastPathComponent == "ArtCNN_R8F64_Chroma.onnx")

        let processor = try CharlotteGPUVideoProcessor(modelLocator: locator, ffmpegRunner: runner)
        let hqReq = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: true,
            upscaleHeight: 144,
            upscaleModel: .r16f96,
            chromaUpscaleMode: .artcnnR8F64Chroma,
            upscalePrecision: .fp32
        )
        let hqFrames = OSAllocatedUnfairLock<[Data]>(initialState: [])
        try await processor.processVideo(
            request: hqReq,
            ffmpegURL: ffmpegURL,
            onHeader: { info in
                #expect(info.width == 256)
                #expect(info.height == 144)
                #expect(info.pixelFormat == .yuv420p10le)
            },
            onFrame: { _, data in
                hqFrames.withLock { $0.append(data) }
            }
        )
        #expect(hqFrames.withLock { $0.count } == 4)
        #expect(runner.activeProcessCount == 0)
    }

    // MARK: - Hardening & Deadlock/Cancel Regression Tests

    @Test
    func `VideoEncoder unblocks cleanly without deadlock when producer fails on a full stalled stdin pipe`() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Mock "ffmpeg" that ignores stdin completely so the 64 KB pipe fills up and blocks writeStdin.
        let stalledScript = dir.appendingPathComponent("stalled_ffmpeg.sh")
        try Data("#!/bin/sh\n/bin/sleep 30\n".utf8).write(to: stalledScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stalledScript.path)

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let encoder = VideoEncoder(ffmpegRunner: runner)
        // Each 256x144 10-bit frame is ~110 KB (> 64 KB POSIX pipe buffer), so frame 0 blocks writeStdin immediately.
        let processor = Synthetic10BitColorBarProcessor(
            width: 256,
            height: 144,
            frameCount: 10,
            failAtFrame: 3
        )
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("unused.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        await #expect(throws: SyntheticTestError(message: "Simulated producer failure at frame 3")) {
            try await encoder.encodeWithProcessor(
                request: req,
                processor: processor,
                muxArguments: [],
                ffmpegURL: stalledScript,
                frameQueueCapacity: 4
            )
        }
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `VideoToolboxEncoder handles non-64-aligned 100x60 dims, non-zero startFrameIndex, unaligned P010 slices, and CMTimeScale overflow`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. CMTimeScale GCD reduction & overflow guard.
        let reduced = try VideoToolboxEncoder.makeFrameTiming(fpsNumerator: 60_000, fpsDenominator: 2_000)
        #expect(reduced.timescale == 30_000)
        #expect(reduced.frameStep == 1_000)
        #expect(throws: EngineError.self) {
            _ = try VideoToolboxEncoder.makeFrameTiming(fpsNumerator: Int(Int32.max) + 101, fpsDenominator: 1)
        }
        #expect(throws: EngineError.self) {
            _ = try VideoToolboxEncoder.makeFrameTiming(fpsNumerator: 0, fpsDenominator: 1)
        }

        // 2. Direct unaligned Data slice test for populateP010PixelBuffer on non-64/non-8-aligned 100x60 buffer.
        let width = 100
        let height = 60
        let refFrame = Synthetic10BitColorBarProcessor.makeFrame(width: width, height: height, frameIndex: 2, totalFrames: 10)
        var padded = Data([0xAA])
        padded.append(refFrame)
        let unalignedSlice = padded[1...] // odd baseAddress byte offset!

        var maybePB: CVPixelBuffer?
        let pbAttrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        let pbStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            pbAttrs as CFDictionary,
            &maybePB
        )
        let pb = try #require(pbStatus == kCVReturnSuccess ? maybePB : nil)
        try VideoToolboxEncoder.populateP010PixelBuffer(
            pb,
            from: unalignedSlice,
            width: width,
            height: height,
            pixelFormat: .yuv420p10le
        )
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, 0)).assumingMemoryBound(to: UInt16.self)
        let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, 1)).assumingMemoryBound(to: UInt16.self)
        let yStrideU16 = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        let uvStrideU16 = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
        let chromaW = width / 2
        let chromaH = height / 2

        refFrame.withUnsafeBytes { raw in
            for row in 0..<height {
                for x in 0..<width {
                    let expected = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: (row * width + x) * 2, as: UInt16.self)) &<< 6
                    #expect(yBase[row * yStrideU16 + x] == expected)
                }
            }
            let uByteOff = width * height * 2
            let vByteOff = uByteOff + chromaW * chromaH * 2
            for row in 0..<chromaH {
                for x in 0..<chromaW {
                    let expU = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: uByteOff + (row * chromaW + x) * 2, as: UInt16.self)) &<< 6
                    let expV = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: vByteOff + (row * chromaW + x) * 2, as: UInt16.self)) &<< 6
                    #expect(uvBase[row * uvStrideU16 + 2 * x] == expU)
                    #expect(uvBase[row * uvStrideU16 + 2 * x + 1] == expV)
                }
            }
        }

        // 3. Full VideoToolboxEncoder round-trip on 100x60 with non-zero startFrameIndex = 10.
        let frameCount = 12
        let processor = Synthetic10BitColorBarProcessor(
            width: width,
            height: height,
            frameCount: frameCount,
            startFrameIndex: 10
        )
        let runner = FFmpegRunner()
        let vtEncoder = VideoToolboxEncoder(ffmpegRunner: runner)
        let outMKV = dir.appendingPathComponent("vt_100x60.mkv")
        let supportsTS = try await runner.supportsMatroskaTimestampScale(ffmpegURL: ffmpegURL)
        try await vtEncoder.encodeWithProcessor(
            request: VideoProcessingRequest(
                sourceVideoURL: dir.appendingPathComponent("unused.ivf"),
                applyRestoration: false,
                upscaleHeight: nil
            ),
            processor: processor,
            crf: 13.0,
            partialOutputURL: outMKV,
            audioURLs: [],
            subtitleURLs: [],
            fontURLs: [],
            defaultAudio: .ja,
            defaultSubtitle: .en,
            supportsTimestampScale: supportsTS,
            ffmpegURL: ffmpegURL
        )

        let probe = try await runner.runRaw(
            executableURL: ffmpegURL,
            arguments: ["-hide_banner", "-debug_ts", "-i", outMKV.path, "-f", "null", "-"],
            captureStdout: false,
            captureStderr: true
        )
        #expect(probe.exitCode == 0)
        #expect(probe.stderrText.contains("hevc (Main 10)"))
        #expect(probe.stderrText.contains("yuv420p10le(tv, smpte170m/bt709/bt709)"))
        let ptsTimes = Self.extractDecodedPTSTimes(from: probe.stderrText)
        try #require(ptsTimes.count == frameCount)
        #expect(abs(ptsTimes[0]) < 0.002, "PTS must start at 0 even when producer frameIndex starts at 10 (got \(ptsTimes[0]))")

        let decodedURL = dir.appendingPathComponent("decoded_100x60.yuv")
        try await runner.runFFmpeg(
            arguments: [
                "-i", outMKV.path,
                "-fps_mode", "passthrough",
                "-f", "rawvideo",
                "-pix_fmt", "yuv420p10le",
                decodedURL.path,
            ],
            errorContext: "Decode 100x60 VideoToolbox MKV",
            ffmpegURL: ffmpegURL
        )
        let decodedData = try Data(contentsOf: decodedURL)
        let frameBytes = VideoPixelFormat.yuv420p10le.frameByteCount(width: width, height: height)
        try #require(decodedData.count == frameBytes * frameCount)
        for idx in 0..<frameCount {
            let (yPSNR, uPSNR, vPSNR) = Self.compute10BitPlanePSNR(
                reference: processor.frames[idx],
                decoded: decodedData.subdata(in: (idx * frameBytes)..<((idx + 1) * frameBytes)),
                width: width,
                height: height
            )
            #expect(yPSNR > 40.0, "100x60 frame \(idx) Y-PSNR \(yPSNR) dB must exceed 40 dB")
            #expect(uPSNR > 40.0, "100x60 frame \(idx) U-PSNR \(uPSNR) dB must exceed 40 dB")
            #expect(vPSNR > 40.0, "100x60 frame \(idx) V-PSNR \(vPSNR) dB must exceed 40 dB")
        }
    }

    @Test
    func `FFmpegSubtitleFilterProcessor handles downstream error without 2-pipe deadlock, surfaces ffmpegFailed, and cancels cleanly`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let req = VideoProcessingRequest(
            sourceVideoURL: dir.appendingPathComponent("unused.ivf"),
            applyRestoration: false,
            upscaleHeight: nil
        )

        // 1. Downstream non-cancel error after frame 1 with 30 large frames (would deadlock if join happened before terminate!).
        let upstreamMany = Synthetic10BitColorBarProcessor(width: 256, height: 144, frameCount: 30)
        let filterOk = FFmpegSubtitleFilterProcessor(
            upstream: upstreamMany,
            videoFilter: "null",
            ffmpegRunner: runner
        )
        await #expect(throws: SyntheticTestError(message: "Downstream abort on frame 1")) {
            try await filterOk.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { _ in },
                onFrame: { idx, _ in
                    if idx == 1 {
                        throw SyntheticTestError(message: "Downstream abort on frame 1")
                    }
                }
            )
        }
        #expect(runner.activeProcessCount == 0)

        // 2. Early FFmpeg crash (invalid filter) with >4 frames must surface EngineError.ffmpegFailed (NOT raw EPIPE!).
        let filterBad = FFmpegSubtitleFilterProcessor(
            upstream: upstreamMany,
            videoFilter: "nonexistent_filter_xyz",
            ffmpegRunner: runner
        )
        let thrown = await #expect(throws: EngineError.self) {
            try await filterBad.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { _ in },
                onFrame: { _, _ in }
            )
        }
        if case .ffmpegFailed(_, let exitCode, _) = thrown {
            #expect(exitCode != 0)
        } else {
            Issue.record("Expected EngineError.ffmpegFailed, got \(String(describing: thrown))")
        }
        #expect(runner.activeProcessCount == 0)

        // 3. Cancellation mid-stream must throw CancellationError (never videoToolboxFailed/ffmpegFailed).
        let upstreamSlow = Synthetic10BitColorBarProcessor(
            width: 128,
            height: 72,
            frameCount: 60,
            delayPerFrame: .milliseconds(25)
        )
        let filterCancel = FFmpegSubtitleFilterProcessor(
            upstream: upstreamSlow,
            videoFilter: "null",
            ffmpegRunner: runner
        )
        let cancelTask = Task {
            try await filterCancel.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { _ in },
                onFrame: { _, _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        cancelTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelTask.value
        }
        #expect(runner.activeProcessCount == 0)
    }

    @Test
    func `FFmpegHardSubFrameProcessor cancellation throws CancellationError and reaps decoder`() async throws {
        let ffmpegURL = try requireLocalFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ivfURL = try await makeSyntheticVP9IVF(
            in: dir,
            width: 128,
            height: 72,
            frameCount: 50,
            ffmpegURL: ffmpegURL
        )
        let runner = FFmpegRunner(terminationGracePeriod: 0.25)
        let hardSubProc = FFmpegHardSubFrameProcessor(videoFilter: "null", ffmpegRunner: runner)
        let req = VideoProcessingRequest(
            sourceVideoURL: ivfURL,
            applyRestoration: false,
            upscaleHeight: nil
        )

        let task = Task {
            try await hardSubProc.processVideo(
                request: req,
                ffmpegURL: ffmpegURL,
                onHeader: { _ in },
                onFrame: { _, _ in
                    try await Task.sleep(for: .milliseconds(35))
                }
            )
        }
        try await Task.sleep(for: .milliseconds(90))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(runner.activeProcessCount == 0)
    }

    // MARK: - Helpers

    private func makeSyntheticVP9IVF(
        in dir: URL,
        width: Int,
        height: Int,
        frameCount: Int,
        ffmpegURL: URL
    ) async throws -> URL {
        let y4mURL = dir.appendingPathComponent("src_\(width)x\(height)_\(frameCount).y4m")
        let ivfURL = dir.appendingPathComponent("src_\(width)x\(height)_\(frameCount).ivf")
        let chromaW = width / 2
        let chromaH = height / 2
        var y4m = Data("YUV4MPEG2 W\(width) H\(height) F30:1 Ip A1:1 C420\n".utf8)
        let marker = Data("FRAME\n".utf8)

        for idx in 0..<frameCount {
            y4m.append(marker)
            var yPlane = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let v = 16 + ((x + y + idx * 9) % 219)
                    yPlane[y * width + x] = UInt8(v)
                }
            }
            y4m.append(contentsOf: yPlane)
            y4m.append(Data(repeating: UInt8(96 + (idx * 7) % 64), count: chromaW * chromaH))
            y4m.append(Data(repeating: UInt8(160 - (idx * 5) % 64), count: chromaW * chromaH))
        }
        try y4m.write(to: y4mURL)

        let runner = FFmpegRunner()
        try await runner.runFFmpeg(
            arguments: [
                "-f", "yuv4mpegpipe", "-i", y4mURL.path,
                "-c:v", "libvpx-vp9", "-b:v", "200k",
                "-f", "ivf", ivfURL.path,
            ],
            errorContext: "Generate synthetic VP9 IVF for 4-stage pipeline test",
            ffmpegURL: ffmpegURL
        )
        return ivfURL
    }

    private static func hostAdvertisesConsistentQualityPreset(width: Int, height: Int) -> Bool {
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let sourceAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var maybeSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &maybeSession
        )
        guard status == noErr, let session = maybeSession else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        guard let presetsRef = VideoToolboxEncoder.copySessionProperty(
            session,
            key: kVTCompressionPropertyKey_SupportedPresetDictionaries
        ),
              let presetsDict = presetsRef as? NSDictionary else {
            return false
        }
        return presetsDict[kVTCompressionPreset_ConsistentQuality as String] is NSDictionary
    }

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func extractDecodedPTSTimes(from stderr: String) -> [Double] {
        var result: [Double] = []
        for line in stderr.split(separator: "\n") where line.contains("decoder ->") && line.contains("pts_time:") {
            guard let range = line.range(of: "pts_time:") else { continue }
            let tail = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            let token = tail.split(separator: " ").first.map(String.init) ?? ""
            if let value = Double(token) {
                result.append(value)
            }
        }
        return result
    }

    private static func compute10BitPlanePSNR(
        reference: Data,
        decoded: Data,
        width: Int,
        height: Int
    ) -> (y: Double, u: Double, v: Double) {
        let yCount = width * height
        let uvCount = (width / 2) * (height / 2)

        func planePSNR(offsetSamples: Int, count: Int) -> Double {
            var sumSq: Double = 0
            reference.withUnsafeBytes { refRaw in
                decoded.withUnsafeBytes { decRaw in
                    for i in 0..<count {
                        let byteOff = (offsetSamples + i) * 2
                        let r = Int(UInt16(littleEndian: refRaw.loadUnaligned(fromByteOffset: byteOff, as: UInt16.self)))
                        let d = Int(UInt16(littleEndian: decRaw.loadUnaligned(fromByteOffset: byteOff, as: UInt16.self)))
                        let diff = Double(r - d)
                        sumSq += diff * diff
                    }
                }
            }
            let mse = sumSq / Double(max(1, count))
            if mse == 0 { return 99.9 }
            return 10.0 * log10((1023.0 * 1023.0) / mse)
        }

        return (
            y: planePSNR(offsetSamples: 0, count: yCount),
            u: planePSNR(offsetSamples: yCount, count: uvCount),
            v: planePSNR(offsetSamples: yCount + uvCount, count: uvCount)
        )
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("charlotte-pipeline-vt-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func requireLocalFFmpeg() throws -> URL {
        let repoTools = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/tools/ffmpeg", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: repoTools.path) {
            return repoTools
        }
        return try FFmpegLocator().requireFFmpeg()
    }
}
