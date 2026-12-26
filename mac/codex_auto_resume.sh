#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_PATH="$SCRIPT_DIR/codex_auto_resume"
SRC_PATH="$SCRIPT_DIR/codex_auto_resume.swift"

if [[ ! -x "$BIN_PATH" || "$SRC_PATH" -nt "$BIN_PATH" ]]; then
  echo "[codex_auto_resume] 正在编译原生二进制..."
  swiftc -O "$SRC_PATH" -o "$BIN_PATH"
fi

exec "$BIN_PATH" "$@"