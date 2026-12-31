# Contributing to Charlotte for macOS

Thank you for your interest in contributing to `charlotte-macos`.

## Prerequisites

- **macOS 27.0+** on **Apple Silicon (`arm64`)**
- **Xcode 27.3+** with the macOS 27 SDK installed
- **Rust (`cargo`)** for building the native `libcharlotte_cards.a` static library
- **XcodeGen** for generating `Charlotte.xcodeproj` from `project.yml`
- **Git**

*(Contributors do **not** need to compile FFmpeg or HarfBuzz locally; minimal static `arm64` binaries are downloaded from immutable GitHub Releases with SHA-256 verification.)*

## Local Setup

1. Clone the repository on macOS 27 Apple Silicon.
2. Export Xcode's official built-in skills into `.agents/skills/` (kept local and gitignored):
   ```bash
   xcrun agent skills export --output-dir .agents/skills --replace-existing
   ```
3. *(Optional, for signed Release archives)* Copy the signing template to a gitignored local override:
   ```bash
   cp Config/LocalSigning.xcconfig.example Config/LocalSigning.xcconfig
   ```
   Edit `Config/LocalSigning.xcconfig` with your local Apple Developer Team ID and signing certificate. Never commit real signing identities, certificates, or `ExportOptions.plist`.

## Engineering Guidelines

Please also read [`AGENTS.md`](AGENTS.md) and [`docs/architecture.md`](docs/architecture.md) for the full technical and compliance guidelines.

- **Pure Swift 6 + AppKit**: Keep the macOS desktop UI strictly in Swift 6 + AppKit (`SWIFT_STRICT_CONCURRENCY = complete`) aligned with the macOS 27 Apple Human Interface Guidelines.
- **Native GPU & Media Stack**: Keep compute native to Metal / `MPSGraph`, Rust (`libcharlotte_cards.a`), `HarfBuzzSubset.xcframework`, and the CI-built minimal static `ffmpeg` — with zero Python/VapourSynth runtime dependencies and zero Hardened Runtime JIT exemptions.
- **Formatting**: Follow `.editorconfig` and `.gitattributes` (UTF-8, LF endings, 4 spaces for Swift/Rust/Python/C/Metal/Shell, 2 spaces for YAML/JSON/Markdown/plist/xcconfig, tabs for `Makefile`).
- **Testing**: Add or update **Swift Testing** (`@Test`, `#expect`, `#require`) suites for new logic and bug fixes. Verify happy paths, cancellation/interruption cleanup, fallback states (`Not encoded`), localization completeness across all 8 locales, and visual parity against upstream `charlotte v3.0.2` where applicable.
- **Self-contained bundles**: Release application bundles must remain `arm64`-only with zero dynamic links to `/opt/homebrew/` or `/usr/local/`, zero JIT entitlements, and pass strict Hardened Runtime `codesign` verification.

## License & Asset Rules

- All contributions are licensed under **GNU General Public License v3.0 (`GPL-3.0-only`)** (see [`LICENSE`](LICENSE)).
- Any new dependency must be GPL-3.0 compatible; preserve third-party notices and Corresponding Source obligations.
- **Do not commit** proprietary game files, `.usm` cutscenes, extracted textures/sounds (`cards/data/`), subtitle dumps (`Subtitle/`), packet-capture secrets (`capture/secrets/`), key catalogs (`keys.json`), proprietary game fonts (`ja-jp.ttf`, `zh-cn.ttf`), Apple-exported `.agents/skills/` files, or personal signing/notarization credentials.

## Submitting a Pull Request

1. Fork the repository and create a focused branch from `main`.
2. Write clear, descriptive commit messages explaining **what** changed and **why**.
3. Run relevant builds and test suites locally on macOS 27 ARM64 and note exact verification steps in the PR description.
4. Complete the checklist in [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md).
5. If porting logic or fixes from upstream [`The-Steambird/charlotte`](https://github.com/The-Steambird/charlotte) or [`The-Steambird/MonsieurVerite`](https://github.com/The-Steambird/MonsieurVerite), cite the upstream commit or issue clearly.
