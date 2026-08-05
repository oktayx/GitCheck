#!/usr/bin/env bash
#
# server.sh - macOS / Linux launcher for the Git Check Dashboard.
#
# Runs the existing PowerShell server without modifying it. On macOS it also
# prepends a local `bin` directory (containing an xdg-open shim) to PATH so
# the server's "open URL / open folder" calls resolve to the native `open`.
#
# Usage:
#   ./server.sh                 # default port 8080
#   ./server.sh -Port 3000      # custom port
#   ./server.sh --port 3000
#   ./server.sh -p 3000

set -euo pipefail

PORT="8080"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -Port|--port|-p)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires a value" >&2; exit 1; }
      PORT="$2"; shift 2 ;;
    -h|--help)
      sed -n '9,13p' "$0"
      exit 0 ;;
    *)
      echo "Warning: ignoring unknown argument '$1'" >&2; shift ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# On macOS, expose the bundled xdg-open -> open shim so server.ps1's calls
# to `xdg-open` succeed without editing the PowerShell script.
if [[ "$(uname)" == "Darwin" ]]; then
  export PATH="$SCRIPT_DIR/bin:$PATH"
fi

# Dependency checks with actionable install hints.
if ! command -v pwsh >/dev/null 2>&1; then
  echo "Error: PowerShell Core (pwsh) was not found on your PATH." >&2
  if [[ "$(uname)" == "Darwin" ]]; then
    echo "Install it with Homebrew:  brew install powershell" >&2
  else
    echo "See: https://learn.microsoft.com/powershell/scripting/install/installing-powershell" >&2
  fi
  exit 1
fi

if ! command -v git >/dev/null 2>&1; then
  echo "Error: git was not found on your PATH." >&2
  if [[ "$(uname)" == "Darwin" ]]; then
    echo "Install it with Homebrew:  brew install git" >&2
  else
    echo "Install git via your package manager." >&2
  fi
  exit 1
fi

exec pwsh -NoProfile -File "$SCRIPT_DIR/server.ps1" -Port "$PORT"
