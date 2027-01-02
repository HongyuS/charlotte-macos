# Charlotte for macOS — System Architecture

This document summarizes the architecture, component boundaries, media/GPU pipeline, asset compliance model, and development roadmap for **Charlotte for macOS (`charlotte-macos`)**.

`charlotte-macos` is an open-source (**GPL-3.0-only**) native macOS port targeting full functional parity with [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) (`v3.0.2`) and [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite), built strictly for **macOS 27.0+ on Apple Silicon (`arm64`)**.

---

## 1. Design Principles

1. **Strictly macOS 27.0+ Apple Silicon (`arm64`)**: No Intel (`x86_64`) slices, no Rosetta fallbacks, and no legacy macOS compatibility shims.
2. **Pure Swift 6 + AppKit UI**: Built directly on AppKit with `SWIFT_STRICT_CONCURRENCY = complete` for 120 Hz scrolling across large `.usm` queues, predictable responder-chain menus/shortcuts, and macOS 27 Apple HIG polish (system Light/Dark appearance, unified toolbar, Inspector split view, native Liquid Glass chrome).
3. **100% Native Media & GPU Compute (Zero Python, Zero VapourSynth, Zero JIT)**: Replaces the upstream Python + VapourSynth + DirectML/ONNX Runtime + MoltenVK stack with native Swift 6, Metal compute shaders, `MPSGraph`, a single C-ABI Rust static library, `HarfBuzzSubset.xcframework`, and a minimal static `ffmpeg` binary — keeping the signed `.app` compact and completely free of Hardened Runtime JIT exemptions.
4. **Zero Bundled Proprietary Game Assets**: Neither the Git repository nor distributed `.app` bundles embed game textures, audio, cutscenes, subtitles, or game fonts.

---

## 2. High-Level Component Architecture

```text
+-------------------------------------------------------------------+
|  Charlotte.app (Pure Swift 6 + AppKit, macOS 27 Apple HIG)        |
|  - Main Split View: Queue (NSTableView) | Right Inspector | Log   |
|  - Native Settings (⌘,), Release History, Asset Download Sheet    |
+---------------------------------+---------------------------------+
                                  |
    +-----------------------------+-----------------------------+
    | (in-process Swift actor)                                  |
    v                                                           v
+---------------------------------------------+   +---------------------------+
|  CharlotteEngineCore (Swift Package)        |   |  charlotte-cli (Swift)    |
|  - USM Demux, Key Catalog & Key Recovery    |<--|  Headless CLI & --json    |
|  - HCA Audio Decode, Subtitle ASS Builder   |   |  NDJSON Event Stream      |
|  - Zero-Copy Memory-Mapped IVF Splicer      |   +---------------------------+
|  - AssetManager (On-Demand Downloads)       |
|  - Local Wine Genshin Font Discovery        |
+-------+------------------+------------------+-------+
        |                  |                          |
        v                  v                          v
+---------------+  +----------------------+  +-------------------------------+
| Metal +       |  | Native Static Libs   |  | Bundled CLI Helper            |
| MPSGraph      |  | - libcharlotte_      |  | - Minimal static arm64 ffmpeg |
| - Restoration |  |   cards.a (Rust)     |  |   (VP9 decode, 10-bit x265,   |
|   Shaders     |  | - HarfBuzzSubset.    |  |   VP9 encode, Opus/FLAC/HCA,  |
| - ArtCNN      |  |   xcframework        |  |   CoreText libass)            |
|   (FP32/FP16) |  +----------------------+  +-------------------------------+
+---------------+
```

### Key Boundaries

- **`CharlotteEngineCore` (Swift Package)**: Owns all non-UI domain logic behind a clean actor protocol (`CutsceneEngine`) so both `Charlotte.app` and headless `charlotte-cli` execute identical code paths and share comprehensive **Swift Testing** suites.
- **`Charlotte.app` (AppKit)**: Pure UI layer consuming structured progress, log, and result events from `CharlotteEngineCore`. Holds zero media-codec or subprocess logic directly in view controllers.
- **Deferred Live Packet Capture**: Exposed behind an optional protocol extension point (`CaptureFeatureProviding`) so core decryption, restoration, upscaling, and name-card workflows ship cleanly without dead UI controls, while allowing multi-interface `libpcap` capture and an optional notarized `SMAppService.daemon` helper to integrate later.

---

## 3. Desktop UI & Apple HIG Model

- **Workspace Layout**: Outer `NSSplitViewController` pairing the main queue workspace with a toggleable right-side **Inspector** (`⌥⌘I`) showing full file metadata, cipher generation, copyable video key, available subtitles, font/name-card readiness, and output preview. An inner vertical split provides a collapsible bottom **Log** drawer (`⌥⌘L`, ring-buffered `NSTextView` with incremental appends and smart bottom-pin auto-scroll).
- **Decoupled Selection vs. Batch Inclusion**: Table row selection (`selectedRowIndexes`) drives the right-side Inspector and contextual edit actions, while explicit Column 0 checkmarks (toggled via click or `Space`) control batch conversion scope (`Start Checked` vs. `Start All`) so inspecting any cutscene never resets checked queue items.
- **Complete `v3.0.2` Status & Fallback Fidelity**:
  - Distinct statuses: `Pending`, `Queued`, `Running`, `Done` (green), **`Not encoded` (amber warning)**, `Skipped`, `Error` (red), and `Cancelled`.
  - When a requested re-encode or name-card bake fails and falls back to a lossless or card-only mux, the file is marked `Not encoded` (with its valid fallback output path preserved) and listed in a batch-end warning summary rather than silently appearing as `Done`.
- **Native Preferences (`⌘,`)**: Toolbar-style `NSTabViewController` (`General`, `Output & MKV`, `Video & x265`), live 8-language switching without restart, smart-quote/dash-disabled `x265` parameter editing with default-fingerprint reset, and immutable per-run option snapshots.
- **Operational Safeguards**:
  - Holds `ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], ...)` across **all** active conversion modes (lossless, cracking, card splicing, and full re-encodes) to prevent macOS App Nap throttling while minimized or occluded.
  - Writes outputs to `<stem>.mkv.part` in the target directory and detaches `.mkv.part` from cleanup once muxing completes, preserving finished encodes if atomic replacement fails (e.g., locked destination or disconnected external volume).
  - Deterministically terminates and reaps child `ffmpeg` processes and cleans up intermediates on cancellation or `SIGINT`/`SIGTERM` unless `--no-cleanup` is enabled.

---

## 4. Media, GPU Compute & Visual Parity Pipeline

### 4.1 Demux, Key Recovery & Subtitles
- **USM Demuxing & Cracking**: Pure Swift implementation handling legacy and modern cipher generations, key catalog lookup, manual keys, and local key recovery.
- **Subtitle Generation & Font Subsetting**: Converts community `.srt` cues into official-style `.ass` scripts and subsets only referenced glyphs from the user's local game fonts using `HarfBuzzSubset.xcframework` (no Python `uharfbuzz` dependency).

### 4.2 Super-Resolution (`ArtCNN` via Metal + `MPSGraph`)
- **Direct Weight Loading**: Bundles the MIT-licensed `ArtCNN` `v1.6.2` weights (`ArtCNN_R8F64.onnx` ~3.5 MiB default, optional `ArtCNN_R16F96.onnx` ~15.6 MiB high-quality luma doubler, and optional `ArtCNN_R8F64_Chroma.onnx` ~3.5 MiB luma-guided chroma reconstructor) and infers each model's R-series topology directly in Swift via a minimal protobuf reader — zero ONNX Runtime, zero Python, and zero CoreML conversion step.
- **Zero Neural Network at 1080p**: When upscaling is disabled (`1080p` source), all Luma and Chroma ArtCNN models are strictly bypassed, keeping lossless stream-copy (and keyframe-bounded card splicing) intact.
- **Luma Execution Modes**:
  - **Default (`ArtCNN_R8F64`, `FP32` on Metal/`MPSGraph`)**: Bit-accurate against upstream FP32 reference output, avoiding CoreML Neural Engine FP16 quantization corruption on 10-bit video.
  - **Optional High-Quality Luma (`ArtCNN_R16F96`)**: 16 residual blocks / 96 channels (51 conv layers, ~4.4× compute vs `R8F64`) with `64px`-overlap tiling (`> 51px` receptive field) for zero-seam reconstruction.
  - **Automatic Memory-Safe Tiling**: Automatically chooses full-frame, 2×2, or 3×3 tiling based on unified memory budget, model topology, and precision (`32px` overlap for 27-layer models; `64px` overlap for 51-layer `R16F96`).
  - **Optional `FP16` Fast Mode**: Opt-in GPU `FP16` path on `MPSGraph` for users prioritizing speed over strict FP32 tolerance.
- **Chroma Upscaling Modes**:
  - **Default (`Lanczos-3`)**: Async MPEG-2 left-sited Metal `Lanczos-3` overlapping with CPU luma dithering.
  - **Optional Luma-Guided Chroma (`ArtCNN_R8F64_Chroma`)**: Runs at source 1080p resolution with `SMPTE 170M → BT.709` input matrix conversion, reconstructs 4:4:4 chroma guided by 1080p luma, rotates chroma back to `SMPTE 170M` via the exact `Y`-independent 2×2 inverse matrix, and resamples with phase-aligned MPEG-2 left siting to target 4:2:0 (`1280×720` for 1440p, `1920×1080` for 2160p).

### 4.3 Video Restoration & Encoding
- **Metal Restoration Shaders**: Implements upstream's 16-bit restoration chain (`deblock_qed`, multi-scale Retinex/Prewitt detail mask, dual-pass `placebo_deband`, and 10-bit dithering) directly on Metal.
- **Encoding**:
  - **Default (`libx265` 10-bit)**: Uses upstream's tuned anime `x265` parameters piped via `yuv4mpegpipe` to minimal static `ffmpeg` for visual parity.
  - **Optional Fast Mode (macOS 27 VideoToolbox)**: Opt-in `VTCompressionSession` HEVC Main10 mode using macOS 27's `ConstantQualityFactor` / `ConsistentQuality` rate control (clearly labeled as trading anime-specific `libx265` detail preservation for hardware encode speed).
- **Golden-Frame Visual Parity Gate**: Automated verification compares Metal restoration, `MPSGraph` upscaling (full-frame and 2×2 tiled), and Rust name-card outputs against reference frames from upstream `charlotte v3.0.2` to catch shader or seam regressions early.

### 4.4 Animated Name Cards & Zero-Copy IVF Splicing
- **`libcharlotte_cards.a` (Rust)**: Consolidates upstream's Rust rasterizer together with card scene geometry, animation curves, and texture compositing behind a coarse-grained C ABI (one call per frame, zero PyO3/NumPy coupling).
- **Zero-Copy IVF Splicing**: Parses VP9 `.ivf` headers and keyframe boundaries over memory-mapped `Data` (`Range<Int>` packet descriptors) without duplicating the video stream in memory, re-encoding only the keyframe-bounded segment around the card when full re-encoding is disabled.

---

## 5. Prebuilt Native Toolchain & GPL-3.0 Compliance

Contributors never compile FFmpeg or HarfBuzz locally. A dedicated GitHub Actions workflow builds and publishes immutable, SHA-256-verified `arm64` archives paired directly with their complete Corresponding Source tarballs (satisfying **GPL-3.0 Section 6(d)**):

1. **Minimal Static `ffmpeg` (`arm64`)**:
   - Built from pinned FFmpeg `master` (or release with `-timestamp_scale`) with only the codecs and filters Charlotte needs: `vp9` decoder (built-in NEON), `libx265` (8+10-bit), `libvpx-vp9`, `libopus`, `flac`, `hca`, `rawvideo`, `libass` (**CoreText-only**, zero Fontconfig), and essential muxers/filters.
   - `CharlotteEngineCore` probes `ffmpeg -h muxer=matroska` once at startup and passes `-timestamp_scale 1000000` only when supported, keeping compatibility across both FFmpeg 8/9 releases and FFmpeg `master`/10+.
2. **`HarfBuzzSubset.xcframework` (`arm64`)**:
   - Built in the same workflow from pinned HarfBuzz sources with `-Dfreetype=disabled` and verified to contain zero undefined FreeType (`_FT_*`) symbols, providing standalone font subsetting directly from Swift.
3. **License & Hardened Runtime Posture**:
   - Every linked library (`x265`, `libvpx`, `opus`, `freetype` under `GPL-2.0-or-later`, `harfbuzz`, `fribidi`, `libunibreak`, `libass`, `ArtCNN`, `Sparkle 2`, `swift-markdown`, Rust crates) is verified compatible with **GPL-3.0-only**.
   - Every Mach-O binary inside `Charlotte.app` is verified `arm64`-only (`lipo -archs`), free of `/opt/homebrew/` or `/usr/local/` dynamic links (`otool -L`), signed inside-out with Hardened Runtime (`--options runtime --timestamp`) and **zero JIT entitlements**, and validated with `codesign --verify --deep --strict`.

---

## 6. On-Demand Runtime Assets & Local Font Discovery

| Asset | Storage Location | Source | Integrity & Policy |
|---|---|---|---|
| `ArtCNN_R8F64.onnx`, `ArtCNN_R16F96.onnx`, `ArtCNN_R8F64_Chroma.onnx` (MIT) | Bundled in `Charlotte.app` | Upstream `ArtCNN` (`v1.6.2`) | Bundled (~22.6 MiB total) so offline standard & high-quality upscaling work immediately |
| `cards/data/*` (name-card textures, JSON, audio) | `~/Library/Application Support/Charlotte/` | Upstream `The-Steambird/charlotte` pinned archive | Downloaded on demand only when queued cutscenes use name cards; SHA-256 verified, path-traversal safe, atomic swap |
| `keys.json` | `~/Library/Application Support/Charlotte/` | Upstream `The-Steambird/charlotte` | Fetched and cached on demand |
| Community `Subtitle/` (`.srt`, 15 languages) | `~/Library/Application Support/Charlotte/` | Dimbreath GitLab + GitHub mirror fallback | Synced on demand |
| Game fonts (`ja-jp.ttf`, `zh-cn.ttf`) | Read/copied from user's local game directory | Local macOS Wine / CrossOver Genshin Impact installation | Discovery strictly anchored to `GenshinImpact_Data` / `YuanShen_Data` AND validated via CoreText family names (`SDK_JP_Web` / `SDK_SC_Web`) to avoid picking up fonts from other games |

---

## 7. Development Roadmap

1. **Foundation & Lossless Pipeline**
   - CI toolchain workflow (`ffmpeg` minimal static `arm64` + `HarfBuzzSubset.xcframework` + Corresponding Source releases)
   - `CharlotteEngineCore` + `charlotte-cli`: USM demux, key catalog & local key recovery, HCA audio transcoding, ASS subtitle generation & HarfBuzz subsetting, lossless MKV muxing, safe Wine Genshin font discovery, and on-demand `AssetManager`
   - Pure Swift 6 + AppKit main window (`NSTableView` queue, Inspector, collapsible Log, native `⌘,` Settings, 8 locales, `Not encoded` fallback state, Release History)
2. **Super-Resolution & Animated Name Cards**
   - Pure-Swift `ArtCNN_R8F64.onnx` reader + Metal/`MPSGraph` FP32/FP16 upscaling with automatic `32px`-overlap 2×2 tiling
   - Consolidated Rust `libcharlotte_cards.a` C-ABI renderer + zero-copy memory-mapped VP9 `.ivf` splicing
   - Golden-Frame parity test suite against upstream `charlotte v3.0.2`
3. **GPU Video Restoration & Encoding Polish**
   - Metal restoration shaders (`deblock_qed`, detail-masked `placebo_deband`, 10-bit dithering) verified under the Golden-Frame parity gate
   - Optional macOS 27 VideoToolbox (`ConstantQualityFactor`) fast encode mode alongside default 10-bit `libx265`
   - Hardened Runtime Developer ID notarization, Sparkle 2 updates, and tag-vs-version + 8-locale CI release gates
4. **Live Packet Capture**
   - Multi-interface `libpcap` key capture engine for Wine-hosted Genshin Impact traffic on macOS
   - Optional notarized `SMAppService.daemon` BPF helper plugged into the `CaptureFeatureProviding` extension point, with transparent user-approved setup guidance
