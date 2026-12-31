# Security Policy

## Supported Versions

`charlotte-macos` targets **macOS 27.0+ on Apple Silicon (`arm64`)**. Security fixes are applied to the `main` branch and the latest published release.

| Version | Supported |
| ------- | --------- |
| `main` (development) | Yes |
| Latest release | Yes |
| Older releases | No |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, please report them privately using **GitHub Security Advisories** on this repository (*Security -> Advisories -> Report a vulnerability*).

When submitting a report, please include:

- A clear description of the vulnerability and its potential impact
- Affected commit hash or release version
- macOS version and Apple Silicon hardware model
- Minimal reproduction steps or proof-of-concept input (do not attach copyrighted game media)

## Scope

Security issues of particular concern include:

- Unsafe parsing of untrusted `.usm`, `.hca`, subtitle (`.ass`/`.srt`), manifest, or archive files
- Integrity verification bypasses in on-demand asset downloads or self-update flows
- Command injection or unsafe path handling when invoking bundled helper tools or reading external game directories
- Privilege escalation or improper IPC authentication in any privileged helper or daemon components
- Code signing, Hardened Runtime, or entitlement misconfigurations in distributed `.app` bundles

## Response Expectations

Maintainers will acknowledge receipt of private vulnerability reports on a best-effort basis, coordinate investigation and remediation, and publish an advisory or release note once a fix is available.
