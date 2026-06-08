# Git Check Dashboard

A lightweight single-file web app that scans a folder for git repositories and displays their status in a browser dashboard. Built with pure PowerShell and vanilla HTML/CSS/JS — no dependencies required.

![Git Check Dashboard](dashboard.png)

## Features

- Scan any top-level folder for git repositories (1 level deep)
- View branch name, remote URL, and dirty/clean status for each repo
- Actions per repo: Open in file manager, Git Fetch, Git Pull, View detailed status
- Filter bar to quickly narrow down results:
  - **Repo** — show all folders or git repos only
  - **Status** — filter by clean / dirty working tree
  - **Remote** — filter by has remote / no remote
- Dark theme UI with toast notifications and modal dialogs
- On-demand refresh via Scan button

## Requirements

- Windows with PowerShell 5.1+ or PowerShell 7+ (cross-platform)
- Git installed and available on PATH

## Usage

```powershell
.\server.ps1
```

This starts the server on `http://localhost:8080` and opens it in your default browser.

To use a different port:

```powershell
.\server.ps1 -Port 3000
```

Press **Ctrl+C** in the terminal to stop the server.

## How It Works

- **Backend**: PowerShell `HttpListener` serves the HTML page and REST API endpoints
- **Frontend**: Single-page app embedded in the script as a here-string
- **API routes**:
  - `GET /` — serves the dashboard UI
  - `GET /api/scan?path=<folder>` — scans subdirectories for git repos
  - `GET /api/status?path=<repo>` — returns detailed git status
  - `POST /api/fetch?path=<repo>` — runs git fetch
  - `POST /api/pull?path=<repo>` — runs git pull
  - `POST /api/open?path=<repo>` — opens folder in file manager
