#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_PATH="$SCRIPT_DIR/gemini_auto_allow"
SRC_PATH="$SCRIPT_DIR/gemini_auto_allow.swift"

if [[ ! -x "$BIN_PATH" || "$SRC_PATH" -nt "$BIN_PATH" ]]; then
  echo "[gemini_auto_allow] 正在编译原生二进制..."
  swiftc -O "$SRC_PATH" -o "$BIN_PATH"
fi

exec "$BIN_PATH" "$@"
