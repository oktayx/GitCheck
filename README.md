# Git Check Dashboard

**Version:** 2.1.0

A lightweight single-file web app that scans a folder for git repositories and displays their status in a browser dashboard. Built with pure PowerShell and vanilla HTML/CSS/JS — no dependencies required.

![Git Check Dashboard](dashboard.png)

## Features

- Scan any top-level folder for git repositories (1 level deep; lists immediate subfolders only)
- Fast folder scan: branch and remotes are read directly from `.git` files without spawning git processes
- Click a listed folder name to drill into it and scan its subdirectories; a breadcrumb trail lets you jump back to any parent folder
- View branch name, remote URL, and dirty/clean status for each repo
  - The folder list appears instantly; clean/dirty status is then checked per repo in the
    background (each row shows a "Checking..." indicator). Repos where `git status`
    takes too long (10s timeout) show an "Unknown" badge — click it to retry
  - Status results are cached server-side for 5 minutes (invalidated after a pull),
    so re-scans are fast
- Actions per repo: Open in file manager, Git Fetch, Git Pull, View detailed status, view README (when present)
- README viewer: repos that contain a `readme.md` (any letter case) get a **README** button that
  renders the file as styled markdown in a modal dialog — headings, lists, tables, fenced code
  blocks, blockquotes, and inline formatting, rendered by an embedded dependency-free renderer.
  All content is HTML-escaped (no raw HTML pass-through); images are stripped to alt text and
  links are limited to `http:`/`https:`/`mailto:`
- Filter bar to quickly narrow down results:
  - **Repo** — show all folders or git repos only
  - **Status** — filter by clean / dirty working tree
  - **Remote** — filter by has remote / no remote
- Dark theme UI with toast notifications and modal dialogs
- On-demand refresh via Scan button

## Requirements

### Common (all platforms)
- PowerShell 7+ (`pwsh`) — the cross-platform PowerShell
- Git installed and available on PATH

### Windows
- Windows 10/11 with PowerShell 5.1+ (Windows PowerShell) **or** PowerShell 7+ (`pwsh`)

### macOS
- macOS with PowerShell 7+ (`pwsh`). Install with Homebrew (it is a
  **formula**, not a cask):
  ```bash
  brew install powershell
  brew install git   # if git is not already installed
  ```

> **Why PowerShell 7 on macOS?** The server relies on .NET's `System.Net.HttpListener`,
> whose cross-platform implementation ships with PowerShell 7+. The legacy Windows
> PowerShell 5.1 is Windows-only and cannot run here.

## Usage

### Windows
```powershell
.\server.ps1
```

### macOS / Linux
Use the bundled launcher — it verifies dependencies and wires up the file/URL
opener for macOS automatically:
```bash
./server.sh
```

To use a different port on any platform:
```powershell
# Windows
.\server.ps1 -Port 3000
```
```bash
# macOS / Linux
./server.sh -Port 3000
```

This starts the server on `http://localhost:8080` and opens it in your default browser.

Press **Ctrl+C** in the terminal to stop the server.

## How the macOS support works

The PowerShell server is platform-aware and left untouched. The `server.sh`
launcher:
1. Checks that `pwsh` and `git` are installed (with Homebrew hints if not).
2. On macOS, prepends a local `bin/` directory to `PATH` containing an
   `xdg-open` shim that forwards to the native macOS `open`. The server calls
   `xdg-open` on non-Windows systems; this shim makes those calls succeed on
   macOS without modifying `server.ps1`.
3. Launches `server.ps1` with `pwsh`.

## How It Works

- **Backend**: PowerShell `HttpListener` serves the HTML page and REST API endpoints
- **Frontend**: Single-page app embedded in the script as a here-string
- **API routes**:
  - `GET /` — serves the dashboard UI
  - `GET /api/scan?path=<folder>` — scans subdirectories for git repos
  - `GET /api/dirty?path=<repo>` — returns clean/dirty status for one repo (10s timeout)
  - `GET /api/status?path=<repo>` — returns detailed git status
  - `GET /api/readme?path=<repo>` — returns the repo's `readme.md` (any capitalization) as `{ name, content }`; 404 if absent, error if larger than 1 MB
  - `POST /api/fetch?path=<repo>` — runs git fetch
  - `POST /api/pull?path=<repo>` — runs git pull
  - `POST /api/open?path=<repo>` — opens folder in file manager

## Project layout

| File            | Purpose                                                        |
|-----------------|----------------------------------------------------------------|
| `server.ps1`    | The dashboard server (single-file PowerShell).                |
| `server.sh`     | macOS/Linux launcher; runs `server.ps1` via `pwsh`.           |
| `bin/xdg-open`  | macOS shim mapping `xdg-open` to the native `open` command.   |
