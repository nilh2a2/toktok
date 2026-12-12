# AGENTS.md

## Workflow Rules

- **Always commit and push**: After every code or doc update, stage the changes, create a clear commit (using Conventional Commits like `fix:`, `feat:`, `style:`, `refactor:`, `docs:`), and `git push` to `origin/main` without waiting to be asked.
- **Build, install, and relaunch**: Whenever app code under `Sources/` changes, run:
  ```bash
  INSTALL_TO_APPS=1 ./scripts/build-app.sh && open /Applications/TokTok.app
  ```
  so the updated app is live in `/Applications/TokTok.app`.
- **Keep responses outcome-focused**: The user does not read code—summarize what changed in behavior/UI concisely rather than dumping code details.

## Project Overview

- Native macOS 14+ Swift 6 menu bar app (`TokTok`) monitoring AI model output speed (`tok/s`) across `1m / 5m / 15m` windows.
- `Sources/TokTokCore/`: read-only scanners (`PiScanner`, `AntigravityScanner`, `CommandCodeScanner`), protobuf/JSONL parsing, formatting, and aggregation.
- `Sources/TokTok/`: native `NSStatusItem` two-line Surge-style menu bar renderer (`StatusBarRenderer.swift`), SwiftUI popover (`PopoverView.swift`), launch-at-login controller, and CLI `--once` entrypoint.
- `Tests/TokTokCoreTests/`: Swift Testing suite (`swift test`; requires full Xcode toolchain if `Testing` module is unavailable in CommandLineTools).

## Guardrails

- Keep all local log/SQLite scanners strictly read-only (`SQLITE_OPEN_READONLY` / `immutable=1`, no symlinks, no creating `-wal`/`-shm` files).
- Do not commit build artifacts (`.build/`, `build/`).
