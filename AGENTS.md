# AGENTS.md

Repository guidance for human contributors and AI coding agents working on **Charlotte for macOS (`charlotte-macos`)**.

`charlotte-macos` is an open-source (**GPL-3.0-only**) native macOS port of [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) (targeting `v3.0.2` parity) and [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite), bringing Genshin Impact `.usm` cutscene decryption, subtitle/audio muxing, animated name cards, and Apple Silicon GPU video processing to macOS.

See [`docs/architecture.md`](docs/architecture.md) for the complete system design.

---

## 1. Platform & Native Architecture Baseline

- **Target platform**: Strictly **macOS 27.0+ on Apple Silicon (`arm64` only)**. Do not add `x86_64` / Rosetta build slices or legacy macOS compatibility fallbacks.
- **Desktop UI stack**: **Pure Swift 6 + AppKit** with strict concurrency checking (`SWIFT_STRICT_CONCURRENCY = complete`). Do not introduce SwiftUI into the desktop application UI; use AppKit directly (`NSWindowController`, `NSSplitViewController`, `NSTableView`, `NSToolbar`, `NSTextView`, `NSMenu`, `NSAlert`) for smooth 120 Hz scrolling across large `.usm` queues and predictable responder-chain behavior.
- **Design language**: Follow the **macOS 27 Apple Human Interface Guidelines (HIG)** — system Light/Dark appearance, unified toolbar, full-height right-side Inspector, collapsible log drawer, native keyboard shortcuts, and AppKit Liquid Glass chrome where provided by the OS. Decouple row selection (Inspector focus) from batch checkmarks, and support upstream `v3.0.2`'s distinct `Not encoded` warning fallback status.
- **Native compute & media pipeline (zero Python / zero VapourSynth / zero JIT)**:
  - **Super-resolution**: Run the bundled MIT ArtCNN weights (`ArtCNN_R8F64.onnx` default, optional high-quality `ArtCNN_R16F96.onnx`, and optional luma-guided `ArtCNN_R8F64_Chroma.onnx`) directly on Apple Silicon GPU via **Metal + `MPSGraph`** using a lightweight pure-Swift ONNX initializer parser (`FP32` default with automatic receptive-field-safe tiling on memory-constrained Macs; optional `FP16`; strictly bypassed at 1080p). Do **not** introduce Python, VapourSynth, MoltenVK, MLX, or CoreML Neural Engine FP16 (which causes severe 10-bit quantization error on ArtCNN).
  - **Video restoration**: Implement deblocking, detail-masked debanding, and 10-bit dithering in Metal shaders behind the shared `CharlotteEngineCore` actor pipeline (shared by both the AppKit app and headless `charlotte-cli`).
  - **Animated name cards**: Consolidate the Rust card rasterizer, geometry, and texture compositing into a single C-ABI static library (`libcharlotte_cards.a`) without PyO3/NumPy dependencies.
  - **Encoding & muxing**: Use CI-built minimal static `arm64` `ffmpeg` (`--enable-decoder=vp9`, CoreText `libass`, runtime `-timestamp_scale` capability probe, 10-bit `libx265` default, optional macOS 27 VideoToolbox fast mode) and `HarfBuzzSubset.xcframework` (built without FreeType linkage), downloaded with SHA-256 verification into gitignored `.build/tools/` or `Vendor/` — zero local FFmpeg/HarfBuzz compilation required for contributors.
  - **Deferred live packet capture**: Live key capture is planned for a later milestone behind a clean extension point (multi-interface public `libpcap` + optional notarized `SMAppService.daemon` helper). Do not add placeholder or broken capture UI controls ahead of that work.
- **SDK verification rule**: Never guess or invent macOS 27 AppKit, Metal, `MPSGraph`, VideoToolbox, or Foundation APIs from memory. Verify exact symbol names, availability, and signatures directly against the installed Xcode `MacOSX.sdk` headers before writing code.

---

## 2. Pipeline Robustness Invariants

Preserve the operational safeguards established through upstream `v3.0.2`:

- **Failed re-encode transparency**: Distinguish lossless-by-choice from failed-encode fallback (`encode_failed` → `Not encoded` amber warning status with valid output path + batch-end summary list).
- **Atomic output preservation**: Write to `<stem>.mkv.part` in the destination directory; detach `.mkv.part` from the intermediate cleanup list once muxing succeeds so a failed final rename never destroys a completed encode.
- **Deterministic cancellation & cleanup**: Task cancellation, UI Stop/Skip, and CLI `SIGINT`/`SIGTERM` must explicitly terminate and reap active `ffmpeg` child processes (`SIGTERM` → grace → `SIGKILL`) and clean up intermediates unless `--no-cleanup` is set.
- **App Nap prevention**: Hold `ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], ...)` across **all** active conversion modes (lossless, key recovery, card splicing, and full re-encodes) and keep child `ffmpeg` processes at normal/user-initiated QoS.
- **Zero-copy IVF splicing & read-only hygiene**: Use memory-mapped packet ranges when splicing VP9 `.ivf` segments, and never write scratch or index files into the `.app` bundle or source `.usm` / Wine directories.

---

## 3. Xcode MCP & Official Xcode Skills

- **Local Xcode skills**: Export Xcode's official built-in skills into `.agents/skills/` after cloning or updating Xcode:
  ```bash
  xcrun agent skills export --output-dir .agents/skills --replace-existing
  ```
  `.agents/skills/` is intentionally gitignored because those guidance files are published by Apple under the Xcode SDK license.
- **High-value skills for this repository**:
  - `modernize-tests` — Swift Testing (`@Test`, `#expect`, `#require`, `@Suite`) conventions.
  - `audit-xcode-security-settings` — Hardened Runtime, compiler security warnings, and Enhanced Security build settings.
  - `adopt-c-bounds-safety` — Safe C/FFI boundaries when bridging `libcharlotte_cards.a` and `HarfBuzzSubset.xcframework`.
  - `xctrace` — Instruments CLI profiling, hang triage, and CPU/memory/GPU trace inspection.
  - `macos-touch-gestures` — Public macOS trackpad/gesture APIs when implementing media or queue interactions.
- **Xcode MCP integration**: When an Xcode MCP server (`xcrun mcpbridge`) is connected, prefer its workspace-scoped tools (`BuildProject`, `RunAllTests`, `XcodeListSchemes`, `XcodeGlob`, `XcodeGrep`, `XcodeRead`, `XcodeUpdate`, `AddEntitlement`) for project-registered targets, build verification, and entitlement changes.

---

## 4. Licensing, Legal & Asset Compliance

- **GPL-3.0-only copyleft**: This repository is licensed under the **GNU General Public License v3.0** (see [`LICENSE`](LICENSE)), matching upstream `The-Steambird/charlotte` and `The-Steambird/MonsieurVerite`. Every dependency linked into or combined with `charlotte-macos` must be GPL-3.0 compatible. Any redistributed GPL binaries (such as the CI-built minimal static `ffmpeg` + `libx265`) must preserve license notices and Corresponding Source archives under GPL-3.0 Section 6.
- **Zero bundled game assets or proprietary fonts**:
  - Never commit or embed copyrighted game files, `.usm` cutscenes, extracted game textures/sounds (`cards/data/`), subtitle dumps (`Subtitle/`), packet-capture secrets (`capture/secrets/`), or game fonts (`ja-jp.ttf`, `zh-cn.ttf`) in this repository or inside the signed `.app` bundle.
  - Optional upstream data assets (`cards/data/`, `keys.json`, community `Subtitle/`) must be fetched on demand at runtime into `~/Library/Application Support/Charlotte/` with SHA-256 verification and atomic swaps.
  - Local game fonts must be discovered strictly under `GenshinImpact_Data` / `YuanShen_Data` (never matching unrelated games' SDK directories) and verified via CoreText family names (`SDK_JP_Web` / `SDK_SC_Web`).
  - Only the MIT-licensed ArtCNN model weights (`ArtCNN_R8F64.onnx`, `ArtCNN_R16F96.onnx`, `ArtCNN_R8F64_Chroma.onnx`) are eligible for app bundling.
- **No Apple-proprietary files in Git**: Keep `.agents/skills/`, Xcode SDK headers, and local Developer ID certificates strictly out of version control.

---

## 5. Signing, Notarization & Public Hygiene

- **Zero Hardened Runtime JIT exemptions**: Do not add `com.apple.security.cs.allow-jit`, `com.apple.security.cs.allow-unsigned-executable-memory`, or `com.apple.security.cs.disable-library-validation`.
- **Local signing overrides**: Never hardcode personal Apple Team IDs, developer names, email addresses, signing certificate strings, or notarization credentials in tracked files (`project.yml`, `Makefile`, scripts, docs, or `*.xcconfig`).
  - Copy [`Config/LocalSigning.xcconfig.example`](Config/LocalSigning.xcconfig.example) to gitignored `Config/LocalSigning.xcconfig` (or root `LocalSigning.xcconfig` / `*.xcconfig.local`) for local Developer ID archiving.
  - Keep `ExportOptions.plist` outside the Git working tree (e.g., `/tmp`).
- **Inside-out Hardened Runtime signing**: Release `.app` bundles must sign embedded dylibs, frameworks, and helper executables first with `--options runtime --timestamp`, followed by the outer `.app` bundle, and pass `codesign --verify --deep --strict`.
- **Clean public artifacts**: Never commit local machine absolute paths, personal credentials, temporary scratch notes, or unredacted logs.

---

## 6. Verification & Engineering Standards

- **Test real behavior**: Write unit and integration tests using **Swift Testing** (`@Test`, `#expect`, `#require`). Cover real execution paths, error handling, cancellation, localization key completeness across all 8 locales, and edge cases; never weaken assertions or delete failing tests to obtain a green build.
- **Golden-Frame visual parity gate**: Validate Metal video restoration, `MPSGraph` ArtCNN upscaling (including 2×2 tiled paths), and Rust name-card rendering against reference frames produced by upstream `charlotte` `v3.0.2` (requiring high PSNR/SSIM parity and zero tile seam divergence).
- **Bundle self-containment checks**: Before cutting a release or claiming bundle readiness, verify every Mach-O binary in the `.app` bundle:
  - `lipo -archs <binary>` reports `arm64` only.
  - `otool -L <binary>` contains zero dynamic links to `/opt/homebrew/` or `/usr/local/`.
  - `codesign --verify --deep --strict` succeeds cleanly.
  - Tag/bundle version matches `CFBundleShortVersionString` and `charlotte-cli --version`.
- **Honest reporting**: Distinguish verified source/build/test outcomes from hypotheses. Never claim a fix or feature is verified without running the relevant build and test checks; explicitly note any untested platform paths or limitations.
