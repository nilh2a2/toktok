# TokTok

Native macOS menu bar monitor for real AI model output speed (`tok/s`), modeled like a Unix load average (`1m / 5m / 15m`).

## Features

- **Surge-style two-line menu bar item**: compact, right-aligned short active model name on top over live `1m` speed—no Dock icon, no window chrome, automatic light/dark menu bar adaptation.
- **Minimal popover**: click to view the full per-model `1m / 5m / 15m` table, toggle **Launch at Login**, or quit.
- **Read-only & zero-intrusion**: reads local logs/databases directly via Swift `FileManager` and system `libsqlite3` (`SQLITE_OPEN_READONLY` / `immutable=1`) without writing or creating journal files.
- **Data sources** (automatically detected):
  - **Pi**: `~/.pi/agent/sessions/**/*.jsonl`
  - **Antigravity CLI**: `~/.gemini/antigravity-cli/conversations/*.db`
  - **Command Code (`cmd`)**: `~/.commandcode/projects/**/*.jsonl`

## Build & Install

Requires macOS 14+ and Swift 6+.

```bash
# Build TokTok.app in ./build/TokTok.app
./scripts/build-app.sh

# Build and install to /Applications/TokTok.app
INSTALL_TO_APPS=1 ./scripts/build-app.sh
open /Applications/TokTok.app
```

## Run Tests

```bash
swift test
```
