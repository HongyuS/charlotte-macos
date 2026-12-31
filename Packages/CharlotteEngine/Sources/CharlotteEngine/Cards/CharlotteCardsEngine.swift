// SPDX-License-Identifier: GPL-3.0-only

import CCharlotteCards
import CharlotteResources
import Foundation
import os

/// Errors thrown when opening or rendering an animated name card via `libcharlotte_cards.a`.
public enum CharlotteCardsError: Error, Sendable, Equatable, LocalizedError {
    case rustLibraryUnavailable
    case closedContext
    case openFailed(detail: String)
    case invalidDimensions(width: Int, height: Int)
    case invalidBufferLength(expected: Int, actual: Int)
    case nativeFailure(statusCode: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .rustLibraryUnavailable:
            "Animated name card native library (libcharlotte_cards.a) is not linked in this build."
        case .closedContext:
            "Animated name card context has already been closed."
        case .openFailed(let detail):
            "Failed to open animated name card: \(detail)"
        case .invalidDimensions(let width, let height):
            "Invalid card render dimensions: \(width)x\(height)."
        case .invalidBufferLength(let expected, let actual):
            "Invalid card frame buffer length: expected \(expected) floats, got \(actual)."
        case .nativeFailure(let code, let message):
            "Native name card error (\(code)): \(message)"
        }
    }
}

/// Timeline and optional audio cue metadata returned by `charlotte_card_open()`.
public struct CardMetadata: Sendable, Equatable {
    public let firstFrame: Int
    public let lastFrame: Int
    public let frameCount: Int
    public let width: Int
    public let height: Int
    public let sound: CardSoundDescriptor?

    /// Half-open 0-based frame range (`firstFrame ..< firstFrame + frameCount`).
    public var frameRange: Range<Int> {
        firstFrame..<(firstFrame + frameCount)
    }

    public init(
        firstFrame: Int,
        lastFrame: Int,
        frameCount: Int,
        width: Int,
        height: Int,
        sound: CardSoundDescriptor?
    ) {
        self.firstFrame = firstFrame
        self.lastFrame = lastFrame
        self.frameCount = frameCount
        self.width = width
        self.height = height
        self.sound = sound
    }
}

/// Safe Swift wrapper around an opaque Rust `CharlotteCardContext *` handle.
///
/// Matches the thread-safety contract documented in `charlotte_cards.h`: once opened,
/// `generateTextASS()`, `renderFrame(index:)`, and `compositeFrameRGB(...)` may be called
/// concurrently across threads until `close()` (or `deinit`) releases the native handle.
public final class CardContext: @unchecked Sendable {
    private struct HandleBox: @unchecked Sendable {
        var pointer: OpaquePointer?
    }

    public let metadata: CardMetadata
    private let handleLock: OSAllocatedUnfairLock<HandleBox>

    /// Whether this binary was linked with `libcharlotte_cards.a`.
    public static var isNativeLibraryLinked: Bool {
        #if CHARLOTTE_HAS_RUST_CARDS
        true
        #else
        false
        #endif
    }

    /// Returns the human-readable description for a `CharlotteCardStatus` raw code from `libcharlotte_cards.a`.
    public static func statusMessage(for rawStatus: Int32) -> String {
        #if CHARLOTTE_HAS_RUST_CARDS
        let status = CharlotteCardStatus(rawValue: UInt32(bitPattern: rawStatus))
        return nativeMessage(for: status)
        #else
        return "rust_cards_unlinked(\(rawStatus))"
        #endif
    }

    #if CHARLOTTE_HAS_RUST_CARDS
    private static func nativeMessage(for status: CharlotteCardStatus) -> String {
        guard let ptr = charlotte_card_status_message(status) else {
            return "status(\(status.rawValue))"
        }
        return String(cString: ptr)
    }
    #endif

    /// Checks whether `<dataDirectory>/<sharedStem>.json` exists without triggering a full native load.
    public static func cardDefinitionURL(dataDirectory: URL, stem: String) -> URL? {
        guard !stem.isEmpty,
              !stem.contains("/"),
              !stem.contains("\\"),
              !stem.contains(".."),
              !stem.contains("\0") else {
            return nil
        }
        let shared = SubtitleSyncManager.stripGenderSuffix(stem)
        let candidate = dataDirectory.appendingPathComponent("\(shared).json", isDirectory: false)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Opens a name card display list (`<dataDirectory>/<sharedStem>.json`) for `(width, height)` and `language`.
    public init(
        dataDirectory: URL,
        stem: String,
        language: SubtitleLanguage,
        width: Int,
        height: Int
    ) throws {
        guard width > 0, height > 0, width <= Int(UInt32.max), height <= Int(UInt32.max) else {
            throw CharlotteCardsError.invalidDimensions(width: width, height: height)
        }

        #if CHARLOTTE_HAS_RUST_CARDS
        var rawInfo = CharlotteCardInfo()
        var errBuf = [CChar](repeating: 0, count: 1024)

        let rawHandle: OpaquePointer? = dataDirectory.path.withCString { cDataDir in
            stem.withCString { cStem in
                language.rawValue.withCString { cLang in
                    errBuf.withUnsafeMutableBufferPointer { errPtr in
                        charlotte_card_open(
                            cDataDir,
                            cStem,
                            cLang,
                            UInt32(width),
                            UInt32(height),
                            &rawInfo,
                            errPtr.baseAddress,
                            errPtr.count
                        )
                    }
                }
            }
        }

        guard let handle = rawHandle else {
            let diagnostic = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "Unknown error" }
                return String(cString: base)
            }
            let message = diagnostic.isEmpty ? "charlotte_card_open returned NULL" : diagnostic
            throw CharlotteCardsError.openFailed(detail: message)
        }

        let sound: CardSoundDescriptor?
        if rawInfo.has_sound {
            let fileName = withUnsafeBytes(of: rawInfo.sound_file) { raw -> String in
                let bytes = raw.bindMemory(to: UInt8.self)
                let length = bytes.firstIndex(of: 0) ?? bytes.count
                return String(decoding: bytes[0..<length], as: UTF8.self)
            }
            if !fileName.isEmpty {
                let soundURL = dataDirectory
                    .appendingPathComponent("sounds", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false)
                sound = CardSoundDescriptor(
                    fileURL: soundURL,
                    startSeconds: rawInfo.sound_start_seconds,
                    gain: rawInfo.sound_gain
                )
            } else {
                sound = nil
            }
        } else {
            sound = nil
        }

        self.metadata = CardMetadata(
            firstFrame: Int(rawInfo.first_frame),
            lastFrame: Int(rawInfo.last_frame),
            frameCount: Int(rawInfo.frame_count),
            width: Int(rawInfo.width),
            height: Int(rawInfo.height),
            sound: sound
        )
        self.handleLock = OSAllocatedUnfairLock(initialState: HandleBox(pointer: handle))
        #else
        throw CharlotteCardsError.rustLibraryUnavailable
        #endif
    }

    deinit {
        close()
    }

    /// Deterministically releases the underlying Rust context (idempotent).
    public func close() {
        #if CHARLOTTE_HAS_RUST_CARDS
        let box = handleLock.withLock { state -> HandleBox in
            let current = state
            state.pointer = nil
            return current
        }
        if let handle = box.pointer {
            charlotte_card_close(handle)
        }
        #else
        handleLock.withLock { state in
            state.pointer = nil
        }
        #endif
    }

    /// Generates the complete ASS v4+ text script for this card and configured language.
    public func generateTextASS() throws -> String {
        #if CHARLOTTE_HAS_RUST_CARDS
        guard let handle = handleLock.withLock({ $0 }).pointer else {
            throw CharlotteCardsError.closedContext
        }
        var outPtr: UnsafeMutablePointer<CChar>?
        var outLen: Int = 0
        let status = charlotte_card_generate_text_ass(handle, &outPtr, &outLen)
        defer {
            if let outPtr {
                charlotte_card_free_string(outPtr)
            }
        }
        guard status == CHARLOTTE_CARD_OK else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: status.rawValue),
                message: Self.nativeMessage(for: status)
            )
        }
        guard let outPtr else {
            return ""
        }
        let buffer = UnsafeRawBufferPointer(start: outPtr, count: outLen)
        return String(decoding: buffer, as: UTF8.self)
        #else
        throw CharlotteCardsError.rustLibraryUnavailable
        #endif
    }

    /// Renders a single card frame's shader and starfield layers into a premultiplied RGBA float buffer.
    public func renderFrame(index: Int) throws -> [Float] {
        #if CHARLOTTE_HAS_RUST_CARDS
        guard index >= 0, index < metadata.frameCount else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: CHARLOTTE_CARD_ERR_FRAME_OUT_OF_RANGE.rawValue),
                message: Self.nativeMessage(for: CHARLOTTE_CARD_ERR_FRAME_OUT_OF_RANGE)
            )
        }
        guard let handle = handleLock.withLock({ $0 }).pointer else {
            throw CharlotteCardsError.closedContext
        }
        let expectedCount = metadata.width * metadata.height * 4
        var rgba = [Float](repeating: 0, count: expectedCount)
        let status = rgba.withUnsafeMutableBufferPointer { buf in
            charlotte_card_render_frame(handle, UInt32(index), buf.baseAddress, buf.count)
        }
        guard status == CHARLOTTE_CARD_OK else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: status.rawValue),
                message: Self.nativeMessage(for: status)
            )
        }
        return rgba
        #else
        throw CharlotteCardsError.rustLibraryUnavailable
        #endif
    }

    /// Composites card frame `index` onto an RGB float buffer in place (`width * height * 3` floats),
    /// interleaving optional libass black/white text burns exactly matching upstream `cards/bake.py`.
    public func compositeFrameRGB(
        index: Int,
        rgb: inout [Float],
        textOverBlackRGB: [Float]? = nil,
        textOverWhiteRGB: [Float]? = nil
    ) throws {
        #if CHARLOTTE_HAS_RUST_CARDS
        let expectedCount = metadata.width * metadata.height * 3
        guard rgb.count == expectedCount else {
            throw CharlotteCardsError.invalidBufferLength(expected: expectedCount, actual: rgb.count)
        }
        if let black = textOverBlackRGB, black.count != expectedCount {
            throw CharlotteCardsError.invalidBufferLength(expected: expectedCount, actual: black.count)
        }
        if let white = textOverWhiteRGB, white.count != expectedCount {
            throw CharlotteCardsError.invalidBufferLength(expected: expectedCount, actual: white.count)
        }
        guard (textOverBlackRGB == nil) == (textOverWhiteRGB == nil) else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: CHARLOTTE_CARD_ERR_INVALID_ARGUMENT.rawValue),
                message: "Both textOverBlackRGB and textOverWhiteRGB must be provided together or both nil."
            )
        }
        guard index >= 0, index < metadata.frameCount else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: CHARLOTTE_CARD_ERR_FRAME_OUT_OF_RANGE.rawValue),
                message: Self.nativeMessage(for: CHARLOTTE_CARD_ERR_FRAME_OUT_OF_RANGE)
            )
        }
        guard let handle = handleLock.withLock({ $0 }).pointer else {
            throw CharlotteCardsError.closedContext
        }

        let status: CharlotteCardStatus
        if let black = textOverBlackRGB, let white = textOverWhiteRGB {
            status = rgb.withUnsafeMutableBufferPointer { rgbBuf in
                black.withUnsafeBufferPointer { blackBuf in
                    white.withUnsafeBufferPointer { whiteBuf in
                        charlotte_card_composite_frame_rgb(
                            handle,
                            UInt32(index),
                            rgbBuf.baseAddress,
                            rgbBuf.count,
                            blackBuf.baseAddress,
                            whiteBuf.baseAddress,
                            expectedCount
                        )
                    }
                }
            }
        } else {
            status = rgb.withUnsafeMutableBufferPointer { rgbBuf in
                charlotte_card_composite_frame_rgb(
                    handle,
                    UInt32(index),
                    rgbBuf.baseAddress,
                    rgbBuf.count,
                    nil,
                    nil,
                    0
                )
            }
        }

        guard status == CHARLOTTE_CARD_OK else {
            throw CharlotteCardsError.nativeFailure(
                statusCode: Int32(bitPattern: status.rawValue),
                message: Self.nativeMessage(for: status)
            )
        }
        #else
        throw CharlotteCardsError.rustLibraryUnavailable
        #endif
    }
}

/// High-level helper resolving card readiness and building ``CardOverlayJob`` descriptors for cutscenes.
public enum CharlotteCardsEngine {
    /// Returns a ``CardOverlayJob`` when `cardsDataDirectory` has a card definition for `stem` AND
    /// the required game font (`ja-jp.ttf` for JP, `zh-cn.ttf` otherwise) is present in `fontURLs`.
    public static func prepareCardJob(
        stem: String,
        language: SubtitleLanguage,
        cardsDataDirectory: URL,
        fontURLs: [URL],
        scriptsDirectory: URL,
        width: Int = 1920,
        height: Int = 1080
    ) -> (job: CardOverlayJob?, missingFontName: String?) {
        guard CardContext.cardDefinitionURL(dataDirectory: cardsDataDirectory, stem: stem) != nil else {
            return (nil, nil)
        }

        let requiredFontKind = FontManager.gameFont(for: language)
        let fontsByName = Dictionary(uniqueKeysWithValues: fontURLs.map { ($0.lastPathComponent, $0) })
        guard let fontURL = fontsByName[requiredFontKind.fileName] else {
            return (nil, requiredFontKind.fileName)
        }

        // Open briefly to extract exact timeline range and optional sound cue.
        guard let context = try? CardContext(
            dataDirectory: cardsDataDirectory,
            stem: stem,
            language: language,
            width: width,
            height: height
        ) else {
            return (nil, nil)
        }
        let meta = context.metadata
        context.close()

        let job = CardOverlayJob(
            stem: stem,
            language: language,
            cardsDataDirectory: cardsDataDirectory,
            fontsDirectory: fontURL.deletingLastPathComponent(),
            scriptsDirectory: scriptsDirectory,
            frameRange: meta.frameRange,
            sound: meta.sound
        )
        return (job, nil)
    }
}
