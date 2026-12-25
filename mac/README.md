# macOS Gemini App 配置 Desktop Commander 与 Cua Driver（默认通过 `mcp-proxy` 绕过 Sandbox）

本指南适用于在 macOS 上为 **Gemini Mac 客户端** 接入本地文件/终端与桌面控制，并与 `windows/` 一样**默认通过 `mcp-proxy` 在宿主 App Sandbox 之外运行 `desktop-commander`**，避免子进程继承 Gemini 客户端沙盒导致内部 CLI / 系统调用受限。

> **适用范围**：仅限运行 Gemini 桌面客户端的本机 macOS 闭环使用（不支持从 Web / 移动端远程控制这台 Mac）。

## 架构说明

- **[Desktop Commander MCP](https://github.com/wonderwhy-er/desktopcommandermcp)**（**默认经 `mcp-proxy` 托管**）：由独立于 Gemini 进程树的本地 LaunchAgent (`com.gemini.mcp-proxy`) 在 `127.0.0.1:8080` 拉起 `desktop-commander`（固定版本 `0.3.5`），彻底绕过宿主 App Sandbox（避免 `x509: OSStatus -26276`、`ps` 报 `Operation not permitted` 等问题）。
- **[Cua Driver](https://aistudio.google.com/learn/partner-cua-computer-use-gemini)**（Local MCP 直连）：macOS 原生屏幕捕捉、无障碍树（Accessibility Tree）解析及键鼠自动化。

> 若你已经熟悉终端，可以先运行仓库提供的辅助脚本完成第 1、3 步基础安装：
> ```bash
> bash mac/setup-local.sh
> ```

---

## 第一步：安装基础环境（含 `mcp-proxy`）

> 在 macOS 交互式 zsh 中直接粘贴带 `#` 的注释行可能触发 `zsh: command not found: #`，以下脚本块均已省略行内注释，可直接复制执行。

### 1.1 安装 Homebrew

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Apple Silicon（M 系列芯片）需将 Homebrew 写入环境变量：

```bash
echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
source ~/.zprofile
```

### 1.2 安装 Node.js 与 Desktop Commander

```bash
brew install node
node -v
npx -v
npm install -g @wonderwhy-er/desktop-commander@0.3.5
```

### 1.3 安装 `uv` 与 `mcp-proxy`

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
uv tool install mcp-proxy
```

---

## 第二步：启动并常驻 `mcp-proxy`（沙盒外托管）

在普通终端（iTerm2 / Terminal）中安装 LaunchAgent，使 `mcp-proxy` 在登录后自动后台监听 `127.0.0.1:8080`（读取 `mac/servers.json`）：

```bash
chmod +x mac/start-proxy.sh mac/install-launchagent.sh
./mac/install-launchagent.sh
```

验证端口是否正常监听：

```bash
lsof -iTCP:8080 -sTCP:LISTEN
```

* 如需临时前台调试而非开机自启，可直接运行 `./mac/start-proxy.sh`。
* 如需卸载 LaunchAgent，执行 `./mac/install-launchagent.sh --uninstall`。
* 如需手动重启后台代理：
  ```bash
  launchctl kickstart -k "gui/$(id -u)/com.gemini.mcp-proxy"
  ```

---

## 第三步：安装并授权 Cua Driver

### 3.1 安装驱动

```bash
/bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
```

### 3.2 授予 macOS TCC 权限

Cua Driver 需要 **辅助功能（Accessibility）** 与 **屏幕录制（Screen Recording）** 两项系统权限：

```bash
cua-driver permissions grant
cua-driver permissions status
```

确认输出中 `Accessibility` 和 `Screen Recording` 均为 `granted`。若显示 `denied` 或 `prompt`，请前往 **系统设置 → 隐私与安全性** 手动开启对应开关。

### 3.3 记录可执行文件绝对路径

macOS 图标启动的 GUI 应用不会继承终端中的自定义 `PATH`，因此建议记录绝对路径填入客户端：

```bash
command -v mcp-proxy desktop-commander cua-driver
```

常见路径示例：
- `mcp-proxy`：`/Users/<username>/.local/bin/mcp-proxy`
- `cua-driver`：`/Users/<username>/.local/bin/cua-driver`
- `desktop-commander`：`/opt/homebrew/bin/desktop-commander`（Apple Silicon）或 `/usr/local/bin/desktop-commander`（Intel）

---

## 第四步：在 Gemini Mac 客户端接入 Local MCP

打开 Gemini 客户端的 **Connected Apps → [Custom Connected Apps](https://support.google.com/gemini/answer/17209137?hl=en&co=GENIE.Platform%3DDesktop)**（注：不同客户端版本入口位置可能不同，部分版本在主界面账户菜单或网页端设置中，桌面版 `Settings` 面板内未必展示 `Allow full file access` 开关），切换至 **Local MCP** 标签页，依次新增两个服务：

### 4.1 Desktop Commander（默认：经 `mcp-proxy` 绕过 Sandbox）
- **Name**：`desktop-commander`
- **Description**：`Local file operations and terminal commands (via mcp-proxy)`
- **Command**：
  ```text
  /Users/<username>/.local/bin/mcp-proxy --transport streamablehttp http://127.0.0.1:8080/servers/commander/mcp
  ```
  > 若你的客户端版本支持直接填本地 StreamableHTTP URL，也可直接填入 `http://127.0.0.1:8080/servers/commander/mcp`。
- **文件访问权限**：保持默认即可（实际读写范围由 `desktop-commander` 自身的 `allowedDirectories` 控制）。

<details>
<summary>备选轻量方案：不经过 mcp-proxy，直连 Local MCP stdio（受宿主 App Sandbox 限制）</summary>

如果仅做普通文本/目录读写、不涉及受沙盒限制的系统调用或内部 CLI，可将 `Command` 直接填为：
- `/opt/homebrew/bin/desktop-commander`（或 `npx -y @wonderwhy-er/desktop-commander@0.3.5 --no-onboarding`）

</details>

### 4.2 Cua Driver
- **Name**：`cua-driver`
- **Description**：`macOS GUI screen and mouse/keyboard control`
- **Command**：`/Users/<username>/.local/bin/cua-driver mcp`（以 `command -v cua-driver` 实际输出为准，注意末尾带 `mcp` 参数）
- **文件访问权限**：无需勾选全盘访问（如界面有该开关）。

---

## 第五步：连通性验证与安全加固

### 5.1 新建会话只读验证

在 Gemini 中发起新对话，发送以下指令：

```text
请调用 @desktop-commander 与 @cua-driver 执行只读检查：
1. 调用 desktop-commander 的 get_config 查看当前配置，并尝试读取 ~/Downloads 的文件列表。
2. 调用 cua-driver 的 check_permissions 确认系统权限，并调用 get_screen_size 获取当前屏幕分辨率。
```

### 5.2 安全与范围加固

建议通过 `desktop-commander` 的 `set_config_value` 将读写范围收窄到指定工作目录并关闭遥测：

```text
请调用 @desktop-commander 的 set_config_value：
1. 将 allowedDirectories 设为 ["/Users/<username>/Downloads", "/Users/<username>/Projects"]
2. 将 telemetryEnabled 设为 false
```

---

## 第六步：常见问题排查

| 异常现象 | 诱发原因 | 处理方案 |
| --- | --- | --- |
| `desktop-commander` 报连接拒绝或超时（`REMOTE_TOOL_TIMEOUT`） | `mcp-proxy` 未启动或需要重启 | 运行 `lsof -iTCP:8080 -sTCP:LISTEN` 检查，或执行 `launchctl kickstart -k "gui/$(id -u)/com.gemini.mcp-proxy"` 重启后重看 `~/Library/Logs/gemini-mcp-proxy.err.log` |
| `spawn ENOENT` 或 `command not found` | Gemini GUI 客户端未继承终端自定义 `PATH` | 终端运行 `command -v mcp-proxy cua-driver`，将绝对路径填入客户端 `Command` |
| Cua Driver 无法截屏或点击失效 | macOS TCC 权限未生效或进程未重启 | 终端重跑 `cua-driver permissions grant && cua-driver permissions status`，确认 `granted` 后**彻底重启 Gemini Mac App** |
| `zsh: command not found: #` | 将带 `#` 的注释文本直接粘贴到了交互式 zsh | 去除 `#` 注释行后逐行执行，或直接运行 `bash mac/setup-local.sh` |

---

## 第七步：可选工具 —— 自动点击工具审批弹窗（`gemini_auto_allow`）

Gemini Mac 客户端在执行本地工具调用时会弹出 `Cancel` / `Allow` 审批卡片（无 `Always allow` 选项）。如需在受控环境下自动通过审批，可使用仓库内置的原生 `AXUIElement` 监听脚本：

- **原理**：直接通过 macOS 无障碍树定位 `id=tab_stop_Allow` 按钮并触发 `kAXPressAction`，**不抢占鼠标焦点**，支持多显示器、非全屏及后台被遮挡状态（请勿 `⌘M` 最小化或 `⌘H` 隐藏窗口，也不要将其他 App 设为原生全屏 Space 覆盖 Gemini）。
- **多会话自动巡检与防打断**：当前页面无审批弹窗时，会自动切换至左侧边栏带 `Needs attention` / `In progress` 标记的后台会话处理审批（非审批类提示冷却 15–20 秒）；若检测到你正在 Gemini 内打字（默认 5 秒内有键盘输入）或输入框有未发送草稿，会暂停切屏，避免打断输入。
- **额度用完 / 会话异常自动暂停**：检测到 `Limit reached` / `You've reached your ...` 或 `Something went wrong`（`Try again` + `Go back`）时，会自动暂停点击 `Allow` 并跳过异常会话（冷却 60 秒），避免在失效会话上反复触发审批。
- **权限要求**：在 **系统设置 → 隐私与安全性 → 辅助功能**（macOS 27+ 中文界面为 **设备控制和数据访问**）中为当前终端（如 iTerm2 / Terminal）开启授权，并 `⌘Q` 重启终端。

```bash
chmod +x mac/gemini_auto_allow.sh
./mac/gemini_auto_allow.sh
```

可选参数与环境变量：
- `--app-policy always|once|off`（或环境变量 `GEMINI_APP_POLICY`）：控制 Computer use 第三方 App 授权弹窗（`Let Gemini work with ...?`）的点击策略，默认 `always`（点击 `Always allow`），可改为 `once`（点击 `Allow once`）或 `off`（不自动处理此类弹窗）。
- `--idle-seconds <秒>`（或环境变量 `GEMINI_IDLE_SECONDS`）：在 Gemini 前台停止键盘输入多少秒后才允许自动切会话，默认 `5.0`。
- 轮询间隔（秒），默认 `1.0`：例如 `./mac/gemini_auto_allow.sh --app-policy once 0.8`。

### 防合盖休眠 / 锁屏挂机建议

macOS 锁屏或合盖休眠后图形会话会挂起，导致 `AXUIElement` 无法点击。如需长时间挂机：
- **有外接显示器**：接通电源并连接外接显示器，使用原生合盖模式（Clamshell Mode）即可保持唤醒；在 **系统设置 → 锁定屏幕** 中调长关闭显示器时间。
- **无外接显示器（Amphetamine）**：安装 App Store 免费的 **Amphetamine**，开启会话后**取消勾选「当显示器关闭时允许系统睡眠」（Allow system sleep when display is closed）**，并保持接通电源（Apple Silicon 如需合盖后插拔电源不休眠，可按提示安装 Power Protect）。
- **命令行临时方案**：`sudo pmset -a disablesleep 1`（**不用或装包前务必执行 `sudo pmset -a disablesleep 0` 恢复**）。

---

## 第八步：可选工具 —— Antigravity（agy）配额恢复自动续跑（`agy_auto_resume`）

Antigravity 桌面端触发基础模型配额上限（`Individual quota reached` / `已达到基础模型配额上限`）后默认不会在配额刷新时自动继续。仓库内置的 `agy_auto_resume` 通过原生 `AXUIElement`（自动为 Electron/Chromium 开启 `AXManualAccessibility`）监听配额卡片并在刷新后自动续跑：

- **自动解析刷新时间**：优先解析配额卡片中的绝对刷新时间（如 `2026/12/26 00:10:16`），其次解析 `Resets in 3h20m57s` 这类相对倒计时，默认额外增加 `+15s` 缓冲。
- **到点自动刷新并续跑**：先点击配额卡片的「刷新」（不会误点「启用超额用量」），重扫确认限额已解除后向输入框发送续跑指令（默认「继续」）；`auto` 模式优先纯后台 AX 写入，若富文本输入框不响应 `AXValue` 则在用户空闲时短暂切前景粘贴（自动备份并还原原剪贴板）再切回原应用。
- **防休眠与防打断**：等待期间通过 `IOPMAssertion` 阻止系统空闲休眠；锁屏自动暂停、解锁立即恢复；检测到你正在操作、输入框有草稿或 Agent 正在生成时自动跳过。审计日志写入 `/tmp/agy_auto_resume.log`。

```bash
chmod +x mac/agy_auto_resume.sh

# 先干跑一次确认能识别到配额卡片和刷新时间
./mac/agy_auto_resume.sh --dry-run

# 常驻监听（配额恢复后自动点刷新并发送“继续”）
./mac/agy_auto_resume.sh --prompt "继续"

# 手动指定时间，成功续跑一次后退出
./mac/agy_auto_resume.sh --at "2026/12/26 00:10:16" --once

# 排查界面更新后的 AX 树结构
./mac/agy_auto_resume.sh --dump-tree
```
