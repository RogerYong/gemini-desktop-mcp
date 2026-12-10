# macOS Gemini App 配置 Desktop Commander 与 Cua Driver（Local MCP）

本指南适用于在 macOS 上通过 **Gemini Mac 客户端的原生 Local MCP** 直连本地文件/终端与桌面控制，无需安装 `mcp-proxy`、OAuth 代理或内网穿透工具。

> **适用范围**：仅限运行 Gemini 桌面客户端的本机 macOS 闭环使用（不支持从 Web / 移动端远程控制这台 Mac）。

## 架构说明

Gemini Mac 客户端直接以本地子进程方式拉起并维护 `stdio` 管道：

- **[Desktop Commander MCP](https://github.com/wonderwhy-er/desktopcommandermcp)**：本地文件读写、目录检索与终端命令执行（建议固定版本 `0.3.5`，与 Windows 端一致，避免 `@latest` 静默升级）。
- **[Cua Driver](https://aistudio.google.com/learn/partner-cua-computer-use-gemini)**：macOS 原生屏幕捕捉、无障碍树（Accessibility Tree）解析及键鼠自动化。

> 若你已经熟悉终端，可以直接运行仓库提供的辅助脚本完成以下第 1～2 步：
> ```bash
> bash mac/setup-local.sh
> ```

---

## 第一步：安装基础环境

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

### 1.3 可选：安装 uv（Python MCP 环境）

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
```

---

## 第二步：安装并授权 Cua Driver

### 2.1 安装驱动

```bash
/bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
```

### 2.2 授予 macOS TCC 权限

Cua Driver 需要 **辅助功能（Accessibility）** 与 **屏幕录制（Screen Recording）** 两项系统权限：

```bash
cua-driver permissions grant
cua-driver permissions status
```

确认输出中 `Accessibility` 和 `Screen Recording` 均为 `granted`。若显示 `denied` 或 `prompt`，请前往 **系统设置 → 隐私与安全性** 手动开启对应开关。

### 2.3 记录可执行文件绝对路径

macOS 图标启动的 GUI 应用不会继承终端中的自定义 `PATH`，因此建议记录绝对路径填入客户端：

```bash
command -v desktop-commander cua-driver
```

常见路径示例：
- `desktop-commander`：`/opt/homebrew/bin/desktop-commander`（Apple Silicon）或 `/usr/local/bin/desktop-commander`（Intel）
- `cua-driver`：`/Users/<username>/.local/bin/cua-driver`

---

## 第三步：在 Gemini Mac 客户端接入 Local MCP

打开 Gemini 客户端的 **Connected Apps → [Custom Connected Apps](https://support.google.com/gemini/answer/17209137?hl=en&co=GENIE.Platform%3DDesktop)**（注：不同客户端版本入口位置可能不同，部分版本在主界面账户菜单或网页端设置中，桌面版 `Settings` 面板内未必展示 `Allow full file access` 开关），切换至 **Local MCP** 标签页，依次新增两个服务：

### 3.1 Desktop Commander
- **Name**：`desktop-commander`
- **Description**：`Local file operations and terminal commands`
- **Command**：`/opt/homebrew/bin/desktop-commander`（以 `command -v desktop-commander` 实际输出为准；若不想全局安装，也可使用 `npx -y @wonderwhy-er/desktop-commander@0.3.5 --no-onboarding`）
- **文件访问权限**：若表单中出现 `Allow full file access` 开关，初始建议保持**不勾选**，后续统一通过第四步的 `allowedDirectories` 白名单控制范围。

### 3.2 Cua Driver
- **Name**：`cua-driver`
- **Description**：`macOS GUI screen and mouse/keyboard control`
- **Command**：`/Users/<username>/.local/bin/cua-driver mcp`（以 `command -v cua-driver` 实际输出为准，注意末尾带 `mcp` 参数）
- **文件访问权限**：无需勾选全盘访问（如界面有该开关）。

---

## 第四步：连通性验证与安全加固

### 4.1 新建会话只读验证

在 Gemini 中发起新对话，发送以下指令：

```text
请调用 @desktop-commander 与 @cua-driver 执行只读检查：
1. 调用 desktop-commander 的 get_config 查看当前配置，并尝试读取 ~/Downloads 的文件列表。
2. 调用 cua-driver 的 check_permissions 确认系统权限，并调用 get_screen_size 获取当前屏幕分辨率。
```

### 4.2 安全与范围加固

建议通过 `desktop-commander` 的 `set_config_value` 将读写范围收窄到指定工作目录并关闭遥测：

```text
请调用 @desktop-commander 的 set_config_value：
1. 将 allowedDirectories 设为 ["/Users/<username>/Downloads", "/Users/<username>/Projects"]
2. 将 telemetryEnabled 设为 false
```

---

## 第五步：常见问题排查

| 异常现象 | 诱发原因 | 处理方案 |
| --- | --- | --- |
| `spawn ENOENT` 或 `command not found` | Gemini GUI 客户端未继承终端自定义 `PATH` | 终端运行 `command -v desktop-commander cua-driver`，将绝对路径填入客户端 `Command` |
| 首次启动 `desktop-commander` 较慢 | 使用 `npx` 时首次需拉取 npm 包 | 推荐全局安装 `npm install -g @wonderwhy-er/desktop-commander@0.3.5` 并使用绝对路径 |
| Cua Driver 无法截屏或点击失效 | macOS TCC 权限未生效或进程未重启 | 终端重跑 `cua-driver permissions grant && cua-driver permissions status`，确认 `granted` 后**彻底重启 Gemini Mac App** |
| `zsh: command not found: #` | 将带 `#` 的注释文本直接粘贴到了交互式 zsh | 去除 `#` 注释行后逐行执行，或直接运行 `bash mac/setup-local.sh` |

---

## 第六步：可选工具 —— 自动点击工具审批弹窗（`gemini_auto_allow`）

Gemini Mac 客户端在执行本地工具调用时会弹出 `Cancel` / `Allow` 审批卡片（无 `Always allow` 选项）。如需在受控环境下自动通过审批，可使用仓库内置的原生 `AXUIElement` 监听脚本：

- **原理**：直接通过 macOS 无障碍树定位 `id=tab_stop_Allow` 按钮并触发 `kAXPressAction`，**不抢占鼠标焦点**，支持多显示器、非全屏及后台被遮挡状态（请勿 `⌘M` 最小化或 `⌘H` 隐藏窗口，也不要将其他 App 设为原生全屏 Space 覆盖 Gemini）。
- **多会话自动巡检与防打断**：当前页面无审批弹窗时，会自动切换至左侧边栏带 `Needs attention` 标记的后台会话处理审批（非审批类提示冷却 15 秒）；若检测到你正在 Gemini 内打字（默认 5 秒内有键盘输入）或输入框有未发送草稿，会暂停切屏，避免打断输入。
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
- **无外接显示器（Amphetamine）**：安装 App Store 免费的 **Amphetamine**，开启会话后**取消勾选「当显示器关闭时允许系统睡眠」（Allow system sleep when display is closed）**，并保持接通电源。
- **命令行临时方案**：`sudo pmset -a disablesleep 1`（**不用或装包前务必执行 `sudo pmset -a disablesleep 0` 恢复**）。

---

## 第七步：进阶 —— 绕过宿主 App Sandbox（`mcp-proxy` 本地代理，与 Windows 端一致）

Gemini Mac 客户端通过 `stdio` 直接拉起的 Local MCP 子进程会继承宿主 App 的 macOS App Sandbox，导致部分依赖系统 `trustd` / `securityd` Mach IPC 或受限系统调用的工具报错（例如 macOS cgo 编译的 Go CLI 报 `x509: OSStatus -26276`，或 `ps` 报 `Operation not permitted`）。

如遇到此类问题，可用与 `windows/` 相同的 **`mcp-proxy`** 让真正执行命令的服务脱离 Gemini 进程树：

1. **安装 `mcp-proxy`**：
   ```bash
   uv tool install mcp-proxy
   ```
2. **在沙盒外终端（iTerm / Terminal）启动 `mcp-proxy`**（读取 `mac/servers.json`，监听 `127.0.0.1:8080`）：
   ```bash
   chmod +x mac/start-proxy.sh
   ./mac/start-proxy.sh
   ```
   如需开机/登录后自动在后台常驻运行，可注册 LaunchAgent（卸载加 `--uninstall`）：
   ```bash
   chmod +x mac/install-launchagent.sh
   ./mac/install-launchagent.sh
   ```
3. **在 Gemini 客户端接入**：
   - 若客户端支持直接填写本地 StreamableHTTP 地址：填入 `http://127.0.0.1:8080/servers/commander/mcp`；
   - 若仅支持 `stdio` 启动命令，使用 `mcp-proxy` 客户端模式转发即可：
     ```text
     /Users/<username>/.local/bin/mcp-proxy --transport streamablehttp http://127.0.0.1:8080/servers/commander/mcp
     ```
