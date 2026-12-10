#!/usr/bin/env bash
set -euo pipefail

# 在沙盒外终端启动 mcp-proxy（与 windows/start-all.ps1 保持一致）
# 用法：./mac/start-proxy.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${MCP_PROXY_PORT:-8080}"
HOST="127.0.0.1"

MCP_PROXY_BIN="$(command -v mcp-proxy || true)"
if [[ -z "$MCP_PROXY_BIN" && -x "$HOME/.local/bin/mcp-proxy" ]]; then
  MCP_PROXY_BIN="$HOME/.local/bin/mcp-proxy"
fi

if [[ -z "$MCP_PROXY_BIN" ]]; then
  echo "未找到 mcp-proxy，请先安装："
  echo "  uv tool install mcp-proxy"
  exit 1
fi

echo "[start-proxy] 启动 mcp-proxy -> http://${HOST}:${PORT}"
echo "  - commander: http://${HOST}:${PORT}/servers/commander/mcp"
echo "  - desktop:   http://${HOST}:${PORT}/servers/desktop/mcp"

exec "$MCP_PROXY_BIN" \
  --host "$HOST" \
  --port "$PORT" \
  --allowed-host "${HOST}:${PORT}" \
  --allowed-host "localhost:${PORT}" \
  --named-server-config "$SCRIPT_DIR/servers.json"
