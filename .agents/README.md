# Local Agent Skills

This directory hosts workspace-scoped agent skills discovered by Xcode, Antigravity, Codex, and compatible coding agents.

## Exporting Official Xcode Built-In Skills

Xcode ships authoritative, Apple-published skill definitions for macOS 27 APIs, Swift Testing migration, Xcode security hardening, C bounds safety, Instruments (`xctrace`), and more.

Because those skill documents are published by Apple under the Xcode and Apple SDKs License Agreement (and are not licensed under GPL-3.0), `.agents/skills/` is intentionally listed in `.gitignore`. Export them locally after cloning:

```bash
xcrun agent skills export --output-dir .agents/skills --replace-existing
```

Re-run the same command after updating Xcode to refresh the local skill definitions.
