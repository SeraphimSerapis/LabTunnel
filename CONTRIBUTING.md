# Contributing to LabTunnel

Bug reports, fixes, and small features are welcome.

## Before you write code

- **Bugs.** Open an issue with your macOS version, install method, and the error text from `labtunnel status <name> --json` (scrub private hostnames).
- **Features and CLI/protocol changes.** Open an issue first to agree on flags, JSON fields, or exit codes before coding.
- **Small fixes and docs.** Open a pull request directly.

## Development setup

Requires Apple silicon on macOS 14+ and Xcode 16+ (Swift 6, or Command Line Tools). Checks run locally via a git `pre-commit` hook rather than GitHub Actions; enable it once per clone:

```sh
git config core.hooksPath .githooks
swift build && swift test
./scripts/build-app.sh
```

Read [AGENTS.md](AGENTS.md) for isolated dev runs, verification commands, and invariants before modifying code.

## Pull requests

- Keep each PR focused on one change, with offline tests covering new or changed behavior.
- Update `CLI.usage` in `Sources/LabTunnelCLI/CLI.swift`, [skills/labtunnel/SKILL.md](skills/labtunnel/SKILL.md), and [README.md](README.md) together when CLI contracts change.
- Preserve backward compatibility in `Tunnel.init(from:)` when adding `Tunnel` fields.
- By contributing, you agree your contributions are licensed under the [MIT License](LICENSE).
