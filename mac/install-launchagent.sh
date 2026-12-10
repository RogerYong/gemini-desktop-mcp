#!/usr/bin/env bash
set -euo pipefail

# 注册 macOS LaunchAgent，使 mcp-proxy 在登录桌面会话后自动在后台无沙盒常驻运行
# 用法：
#   ./mac/install-launchagent.sh            # 安装并立即启动
#   ./mac/install-launchagent.sh --uninstall # 卸载并停止

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.gemini.mcp-proxy"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG_DIR="$HOME/Library/Logs"
UID_NUM="$(id -u)"

if [[ "${1:-}" == "--uninstall" ]]; then
  launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "[install-launchagent] 已卸载 ${LABEL}"
  exit 0
fi

mkdir -p "$HOME/Library/LaunchAgents" "$LOG_DIR"

cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_DIR}/start-proxy.sh</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/gemini-mcp-proxy.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/gemini-mcp-proxy.err.log</string>
</dict>
</plist>
PLIST

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
launchctl kickstart -k "gui/${UID_NUM}/${LABEL}"

echo "[install-launchagent] 已注册并启动 ${LABEL}"
echo "  Plist: ${PLIST_PATH}"
echo "  Logs:  ${LOG_DIR}/gemini-mcp-proxy.{out,err}.log"
