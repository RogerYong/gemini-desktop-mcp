#!/usr/bin/env bash
set -euo pipefail

# macOS Local MCP setup helper for Gemini Desktop App
# Installs/verifies Node.js, @wonderwhy-er/desktop-commander@0.3.5, and cua-driver,
# triggers macOS TCC permission prompts, and prints absolute paths for Gemini App.

COMMANDER_VERSION="${COMMANDER_VERSION:-0.3.5}"

echo "==> Checking Homebrew / Node.js..."
if ! command -v brew >/dev/null 2>&1; then
  echo "Homebrew not found. Install it first:"
  echo '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  brew install node
fi
echo "Node.js: $(node -v)"

echo "==> Installing @wonderwhy-er/desktop-commander@${COMMANDER_VERSION}..."
npm install -g "@wonderwhy-er/desktop-commander@${COMMANDER_VERSION}"

if ! command -v cua-driver >/dev/null 2>&1; then
  echo "==> Installing cua-driver..."
  /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
fi

echo "==> Requesting macOS TCC permissions (Accessibility & Screen Recording)..."
cua-driver permissions grant || true
cua-driver permissions status || true

CMD_PATH="$(command -v desktop-commander || true)"
CUA_PATH="$(command -v cua-driver || true)"

echo ""
echo "================================================================"
echo "Paste these into Gemini Mac App -> Settings -> Local MCP:"
echo "  1) desktop-commander:"
echo "     Command: ${CMD_PATH:-desktop-commander}"
echo "  2) cua-driver:"
echo "     Command: ${CUA_PATH:-cua-driver} mcp"
echo "================================================================"
