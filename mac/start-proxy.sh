#!/usr/bin/env bash
set -euo pipefail

# 在沙盒外终端启动 mcp-proxy（与 windows/start-all.ps1 保持一致）
# 用法：./mac/start-proxy.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${MCP_PROXY_PORT:-8080}"
HOST="127.0.0.1"
COMMANDER_VERSION="${COMMANDER_VERSION:-0.3.5}"

MCP_PROXY_BIN="$(command -v mcp-proxy || true)"
if [[ -z "$MCP_PROXY_BIN" && -x "$HOME/.local/bin/mcp-proxy" ]]; then
  MCP_PROXY_BIN="$HOME/.local/bin/mcp-proxy"
fi

if [[ -z "$MCP_PROXY_BIN" ]]; then
  echo "未找到 mcp-proxy，请先安装："
  echo "  uv tool install mcp-proxy"
  exit 1
fi

if ! command -v desktop-commander >/dev/null 2>&1; then
  echo "[start-proxy] 未找到全局 desktop-commander，正在安装 @wonderwhy-er/desktop-commander@${COMMANDER_VERSION}..."
  npm install -g "@wonderwhy-er/desktop-commander@${COMMANDER_VERSION}"
fi

echo "[start-proxy] 启动 mcp-proxy -> http://${HOST}:${PORT}"
echo "  - commander: http://${HOST}:${PORT}/servers/commander/mcp"

exec "$MCP_PROXY_BIN" \
  --host "$HOST" \
  --port "$PORT" \
  --stateless \
  --allowed-host "${HOST}:${PORT}" \
  --allowed-host "localhost:${PORT}" \
  --named-server-config "$SCRIPT_DIR/servers.json"
