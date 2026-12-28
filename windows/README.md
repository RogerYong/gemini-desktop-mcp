# Windows Remote MCP 部署指南（Tailscale Funnel + OAuth 2.1）

通过 **Tailscale Funnel + `mcp-auth-proxy` + `mcp-proxy`**，将本机 Windows 上的 **Cua Driver**（桌面控制）与 **Desktop Commander**（终端与文件）以符合 Google Gemini 远程 MCP 规范的 **Streamable HTTP + OAuth 2.1 (PKCE)** 方式暴露给 Gemini App（Web / 移动端 / 桌面端均可调用）。

## 架构

```text
Gemini App (Custom apps)
  └─ HTTPS 443  https://<machine>.<tailnet>.ts.net  (Tailscale Funnel，TLS 终结)
       └─ mcp-auth-proxy   127.0.0.1:8443   OAuth 2.1 / PKCE(S256) / 密码登录
            └─ mcp-proxy   127.0.0.1:8080   stdio 聚合 → StreamableHTTP
                 ├─ commander  npx @wonderwhy-er/desktop-commander@0.3.5   (终端 + 文件)
                 ├─ desktop    cua-driver mcp --legacy-mcp                (桌面 Computer Use 工具集)
                 └─ all        aggregator.py → commander + desktop         (单一聚合入口)
```

---

## 前置条件

1. **Node.js >= 22.12**（`desktop-commander` 硬性要求，需提供 `npx`）
2. **uv**：用于安装 Python 版 `sparfenyuk/mcp-proxy`
   ```powershell
   uv tool install mcp-proxy
   ```
3. **Cua Driver**：
   ```powershell
   irm https://cua.ai/driver/install.ps1 | iex
   cua-driver autostart kick
   ```
4. **Tailscale**：已登录本机，并在 Tailscale 后台开启 **MagicDNS** 与 **HTTPS Certificates**。

---

## 快速开始

仓库内所有脚本均基于 `$PSScriptRoot` 解析路径，**可将仓库克隆到任意目录**（下文假设已 `cd` 进入仓库的 `windows` 目录）。

### 1. 克隆仓库并拉取 `mcp-auth-proxy`

`mcp-auth-proxy.exe` 体积约 57 MB，未随仓库提交。运行脚本按钉住的已知版本下载并校验文件大小与 SHA256：

```powershell
git clone git@github.com:RogerYong/gemini-desktop-mcp.git
cd gemini-desktop-mcp\windows
powershell -NoProfile -ExecutionPolicy Bypass -File .\fetch-mcp-auth-proxy.ps1
```

### 2. 启动服务与配置公网入口

```powershell
# 启动 mcp-proxy + mcp-auth-proxy（首次运行会自动生成随机密码至 auth-password.txt）
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-all.ps1

# 注册「当前用户登录时」交互式自启任务（必须为交互式会话，不能用 Windows 服务）
powershell -NoProfile -ExecutionPolicy Bypass -File .\register-task.ps1

# 开启 Tailscale Funnel（首次需管理员权限并按终端链接完成网页授权）
tailscale funnel --bg 8443
tailscale funnel status
```

### 3. 接入 Gemini App

先查看本机自动分配的 Tailscale 域名与登录密码：

```powershell
(tailscale status --json | ConvertFrom-Json).Self.DNSName.TrimEnd('.')
Get-Content .\auth-password.txt
```

在 **Gemini → Settings → Connected Apps → Custom apps** 中依次添加：

- **ALL MCP（推荐单个 Gemini 应用）**：`https://<machine>.<tailnet>.ts.net/servers/all/mcp`
- 可选独立入口 **终端 + 文件**：`https://<machine>.<tailnet>.ts.net/servers/commander/mcp`
- 可选独立入口 **桌面操作**：`https://<machine>.<tailnet>.ts.net/servers/desktop/mcp`
- **OAuth 登录密码**：即 `auth-password.txt` 中的内容（重启不变）。

`all` 由 `aggregator.py` 聚合两个后端，并裁剪少用工具以符合 Gemini 的单 MCP 工具数量和响应体限制。
Windows Cua Driver 新版本默认只提供 3 个高层工具；`servers.json` 中启用 `--legacy-mcp`，使聚合器能收集完整的桌面工具集。

### MCP 控制台与桌面快捷方式

运行以下命令编译状态控制台，并在当前用户桌面创建或更新「MCP Status Console」快捷方式：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-mcp-manager.ps1
```

> 若需调整 `servers.json`（例如额外配置其他盘符或 MCP），修改后需带 `-Restart` 重启生效；脚本内的 Tailscale 域名与盘符均会自动探测。

---

## 日常运维

在 `windows\` 目录下执行：

```powershell
# 幂等启动（两个端口都在监听则直接退出）
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-all.ps1

# 强制重启（修改 servers.json 后使用）
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-all.ps1 -Restart

# 停止服务 / 查看监听端口
powershell -NoProfile -ExecutionPolicy Bypass -File .\stop-stack.ps1
Get-NetTCPConnection -State Listen -LocalPort 8080,8443

# 查看错误日志
Get-Content .\logs\mcp-proxy.err.log, .\logs\mcp-auth-proxy.err.log -Tail 30

# 检查或升级 mcp-auth-proxy 版本
powershell -NoProfile -ExecutionPolicy Bypass -File .\fetch-mcp-auth-proxy.ps1 -Check

# 临时关闭 / 重新打开公网入口（需管理员，基于 Tailscale v1.104.7 验证）
tailscale funnel reset
tailscale funnel --bg 8443
```

> 注：`tailscale funnel reset` 是 `v1.104.7` help 中明确列出的子命令（`SUBCOMMANDS: status | reset`），`tailscale funnel 8443 off` / `--https=443 off` 在该版本 help 中未列出，请勿依赖。

### 可选：自动审批工具（`gemini_auto_allow`）

使用系统内置 `.NET Framework 4.x` 的 `csc.exe` 编译为原生 UI Automation 可执行文件（零外部依赖，已由 `.gitignore` 的 `*.exe` 规则忽略），对齐 macOS 版的多会话切换、防打断、异常暂停与锁屏解锁恢复能力：

```powershell
# 首次运行自动编译并查看当前匹配到的 Gemini 窗口
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemini_auto_allow.ps1 --list-windows

# 正常启动（默认轮询 1s、app-policy=always、防打断 5s）
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemini_auto_allow.ps1

# 常用参数（也支持环境变量 GEMINI_APP_POLICY / GEMINI_IDLE_SECONDS / GEMINI_WINDOW_TITLE）
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemini_auto_allow.ps1 1.5 --app-policy once --idle-seconds 8
```

- `--app-policy always|once|off`（或 `-p`）：控制第三方 App 授权卡片点击策略（默认 `always`，点击“始终允许”后 Gemini 客户端会自动发出一条确认消息继续执行；改为 `once` 则每次仅临时放行）。
- `--window-title <关键词>`：自定义匹配窗口标题关键词（默认匹配 `Gemini` 进程，或标题为 `Gemini` / `Google Gemini` 的 Chrome、Edge、Brave、Electron、WebView2、Firefox 窗口）。

### 网络排障：Clash 关闭 TUN 时让 Gemini 走系统代理

Gemini Windows 桌面端（v1.29.3 实测）同时使用两套网络栈：

- **Electron 渲染/网络服务**：遵循 Windows 系统代理（WinINET），流量进入 Clash 混合端口（如 `127.0.0.1:7897`）。
- **主进程原生 Argo/libcurl 网络栈**：负责 OAuth token 刷新、cookie exchange、后台 flag 轮询等。默认**不读取 Windows 系统代理，也不采用 `HTTPS_PROXY`/`HTTP_PROXY` 环境变量**，会直接 TCP 连接 Google IP 的 443 端口。

因此当 Clash **关闭 TUN、只开系统代理**时，界面/部分请求正常，但原生网络栈会超时并导致整体网络异常：

```text
[ERROR] [curl_api.cc:192] Remapped curl code 28 to 86
oauth_credential.cc: Failed to refresh access token. Transport error: 86
DEADLINE_EXCEEDED: TIMEOUT_EXCEEDED
Background HTTP flag poll timed out: timeoutMs= 15000
```

- 日志位置：`%LOCALAPPDATA%\Google\Gemini\logs\gemini.log`
- 连接特征：`Gemini.exe` 主进程直接连接 Google IP 的 443 端口并卡在 `SynSent`，Clash 连接列表里看不到这些请求；开启 TUN 时裸连接被虚拟网卡接管，所以表现正常。

**修复**：写入当前用户注册表（原生配置加载器 `preference_store_win.cc` 读取 `Software\Google\GeminiApp` 下的 `EnableProxyResolver`，并传给 `argoLib.initialize` 启用 proxy resolver），然后完全退出并重启 Gemini：

```powershell
$key = 'HKCU:\Software\Google\GeminiApp'
New-Item -Path $key -Force | Out-Null
New-ItemProperty -Path $key -Name EnableProxyResolver -PropertyType DWord -Value 1 -Force | Out-Null

Get-Process Gemini -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
Start-Process "$env:LOCALAPPDATA\Google\Gemini\Gemini.exe"
```

**验证**（保持 TUN 关闭、系统代理开启）：

- `gemini.log` 出现 `ArgoLib::Initialize: SysConfig{release_channel=PROD, enable_proxy_resolver=1}`、`Enabling proxy resolver`，随后 `Received access token for '...'` 成功，不再有 `Remapped curl code 28 to 86`。
- Clash 连接列表里 `Gemini.exe` 的 `www.googleapis.com`、`accounts.google.com`、`gemini.google.com` 等连接均走代理链路。
- `Get-NetTCPConnection` 不再出现 Gemini 主进程直连 Google IP 卡在 `SynSent`。

**撤销**：删除该用户级注册表值并重启 Gemini（或改回开启 TUN）：

```powershell
Remove-ItemProperty -Path 'HKCU:\Software\Google\GeminiApp' -Name EnableProxyResolver
```

> 仅修改当前用户（`HKCU`），不影响其它用户，Gemini 升级后仍保留。该问题仅涉及 Gemini 原生网络栈；直接读取 `HTTPS_PROXY` 等环境变量的 CLI 工具（如 Claude Code、Codex CLI）不需要此注册表项。

---

## 端到端验证

### 基础连通性（证明服务可达且鉴权开启）

```powershell
# 1) OAuth 元数据：应返回 200 JSON 且包含 S256
curl.exe --noproxy '*' -s https://<machine>.<tailnet>.ts.net/.well-known/oauth-authorization-server

# 2) 无 Token 请求：应返回 401 且响应头带 WWW-Authenticate
curl.exe --noproxy '*' -i -s -X POST "https://<machine>.<tailnet>.ts.net/servers/commander/mcp" `
  -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" `
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}"
```

### 完整 OAuth + 工具调用验证（401 只证明门在，完整走一遍才证明链通）

1. `POST /.idp/register` 动态注册，记录 `client_id`
2. 生成 PKCE：`code_verifier` + `code_challenge = BASE64URL(SHA256(verifier))`（method `S256`）
3. `GET /.idp/auth?...` 获取登录页 → `POST /.auth/login`（表单字段 `password` 与 `rd`）
4. `POST /.idp/auth/<id>` 授权 → 从回调 URL 提取 `code`
5. `POST /.idp/token`（`grant_type=authorization_code` + `code_verifier`）换取 `access_token`
6. 携带 `Authorization: Bearer ...` 依次调用 `initialize` → `tools/list` → `tools/call`

> 使用 `curl` 发送 JSON 时建议用 `--data-binary @file.json`，直接传字符串容易在 Windows shell 下因转义导致 `Parse error`。

---

## 安全与文件说明

### 安全建议

全盘读写 + 命令执行 + 桌面控制属于极高权限：

- **不用时断网**：执行 `tailscale funnel reset` 即可切断公网入口，本地栈可继续运行。
- **按需裁剪能力**：将 `servers.json` 中 `commander` 的 `"enabled"` 改为 `false` 并 `-Restart`，即可临时仅保留桌面控制（反之亦然）。
- **替换密码登录**：长期使用建议将 `mcp-auth-proxy` 的密码登录切换为 Google 登录（`--google-client-id` / `--google-client-secret` / `--google-allowed-users`），降低单密码泄露风险。
- 切勿将 `auth-password.txt`、`auth-data/` 或访问日志贴入公开聊天记录或截图。

### 目录与忽略文件

| 路径 | 跟踪状态 | 说明 |
| --- | --- | --- |
| `servers.json` | 已跟踪 | named server 定义（`desktop` + `commander`） |
| `start-all.ps1` / `stop-stack.ps1` | 已跟踪 | 单例启动、端口归属校验、日志轮转与进程树清理 |
| `register-task.ps1` | 已跟踪 | 注册交互式 `AtLogOn` 计划任务 |
| `fetch-mcp-auth-proxy.ps1` | 已跟踪 | 下载并校验 `mcp-auth-proxy.exe` |
| `gemini_auto_allow.cs` / `gemini_auto_allow.ps1` | 已跟踪 | 可选的原生 UI Automation 自动审批工具及自动编译启动脚本 |
| `auth-password.txt` | **已忽略** | 自动生成的 40 位随机 OAuth 登录密码 |
| `auth-data/` | **已忽略** | `private_key.pem`（JWT 签名私钥）、`secret`、`db`（客户端与 Token） |
| `logs/` | **已忽略** | 标准输出/错误与访问日志（超过 5 MB 自动轮转为 `.1`） |
| `mcp-auth-proxy.exe` / `gemini_auto_allow.exe` / `*.version.json` | **已忽略** | 本地二进制及其版本记录 sidecar |

---

## 设计决策与踩坑清单

### 架构决策

- **必须用 Funnel，不能用内网 `serve`**：Gemini 远程 MCP 要求公网 HTTPS + Streamable HTTP + OAuth 2.1 (PKCE)，且请求由 Google 云端发起，`tailscale serve` 仅限内网不可达。
- **为什么串联两个代理**：`sparfenyuk/mcp-proxy` 负责多 `stdio` 聚合与 HTTP 暴露（无认证）；`sigbit/mcp-auth-proxy` 负责补齐 OAuth 2.1 授权层（无 `stdio` 聚合），两者职责正交。
- **TLS 交给 Tailscale Funnel**：本地 `mcp-auth-proxy` 必须带 `--no-auto-tls`，避免与 Funnel 抢占证书与 443 端口。
- **状态必须持久化**：`--data-path` 指向本地 `auth-data/` 目录，确保重启后已授权的 OAuth 客户端与 Token 不丢失。

### 实测踩坑记录

1. **绝不能注册为 Windows 服务，必须用 `AtLogOn` 交互式任务**：Session 0 隔离会导致 `cua-driver` 无法截屏或操控桌面。`register-task.ps1` 使用 `LogonType=Interactive`、`RunLevel=Limited`，冷启动后进程均运行在 Session 1。
2. **`@modelcontextprotocol/server-filesystem` 不传目录不会报错退出**（已改用 `desktop-commander`，此条留档）：实测 `2.4.2` 不传目录时会打印等待 `roots` 的提示并正常启动，但远程客户端不发 `roots`，导致文件工具静默失效。若自行启用该 server，务必显式列出盘符。
3. **三个关键参数不能漏**：
   - `mcp-auth-proxy`：`--no-auto-tls`、`--data-path`
   - `mcp-proxy`：`--allowed-host` 必须包含 `127.0.0.1:8080`、`localhost:8080` 以及本机 `.ts.net` 域名（否则 Funnel 转发请求会返回 `421 Invalid Host header`）。
4. **全程以普通用户权限启动，不要用管理员权限**：若旧进程以管理员启动，普通会话的 `Stop-Process` 会因权限不足静默失败，导致新进程 `EADDRINUSE` 崩溃。脚本已通过祖先链保护、进程名匹配与启动后端口归属校验解决此问题。
5. **不要用 `Start-Process -RedirectStandardOutput` 常驻后台**：父 PowerShell 会被管道句柄拖住无法退出，且退出后日志断流；脚本已改用 `cmd.exe /c "... > out 2> err"` 让子进程独立持有文件句柄。
6. **密码字符集不能包含 `%`**：经 `cmd.exe` 传参时 `%` 会被当作环境变量展开导致密码被篡改；`start-all.ps1` 生成的密码字符集已避开 `%` 及其他 shell 元字符。
7. **本机存在 `HTTPS_PROXY` 时的自测**：`curl.exe` 访问本机 Funnel 域名走本地代理会出现 TLS 握手失败（`schannel: failed to receive handshake`），自测时需加 `--noproxy '*'`（不影响 Google 云端访问）。
8. **Gemini App 账号前提（社区经验）**：个人版账号、所在地区已开放、开启活动记录（Keep Activity）、英文界面。
9. **为何不采用 `mcp-server-commands`**：其写死 `detached: true`，在 Windows 上通过 `cmd` 派生的外部程序（`git`、`whoami`、`powershell`）会静默丢失全部 stdout（退出码 0 + 空输出），极易误导模型；`desktop-commander` 无此问题。
10. **`desktop-commander` 的本地状态与权限边界**：
    - 配置位于 `%USERPROFILE%\.claude-server-commander\config.json`（默认 `telemetryEnabled: true`，建议关闭；默认 `allowedDirectories: []` 即全盘可读写）。
    - 审计日志 `%USERPROFILE%\.claude-server-commander\claude_tool_call.log` 不脱敏，切勿整篇外发。
    - 内置 `set_config_value` 允许模型在运行时修改自身配置（如放宽目录限制），仅在完全信任的场景下启用。
    - 固定版本 `0.3.5`，避免 `@latest` 重启时静默升级导致行为变化。
11. **`desktop-commander` 的错误与退出码行为**：命令失败时 `isError` 仍可能为 `false`，且退出码需在后续 `read_process_output` 中查看（且并非完全准确）。关键命令建议在末尾显式打印退出码（如 `; "EXIT=$LASTEXITCODE"`）。
12. **`mcp-proxy` 需修补 `_with_structured_content_text()` 才能透传 `cua-driver` 结构化字段**：`cua-driver` 按 MCP 2025-06-18 规范，在 `content` 中只返回简短摘要文本，把 `target_id`、`tab_id`、`detail.next_call` 等关键字段放在 `structuredContent`；但 Gemini 客户端目前仅消费 `content`，而 `mcp-proxy`（`0.15.2`）的 `%APPDATA%\uv\tools\mcp-proxy\Lib\site-packages\mcp_proxy\proxy_server.py` 默认只在 `result.content` **无任何非空 `TextContent` 时**才把 `structuredContent` 序列化附加到 `content`。
    - **改法**：将 `_with_structured_content_text()` 中的判断 `if result.structuredContent is not None and not any(...):` 改为 `if result.structuredContent is not None:`，使所有 `structuredContent` 均作为 JSON `TextContent` 附加透传，改完后执行 `start-all.ps1 -Restart` 生效。
    - **注意**：每次执行 `uv tool upgrade mcp-proxy` 覆盖该文件后，需重新应用此补丁。
13. **接管已打开浏览器需要 `--grant existing-profile`**：`servers.json` 中 `desktop.args` 必须包含 `"--grant", "existing-profile"`，否则 `browser_prepare` 会因缺少授权拒绝附着到用户现有的 Edge/Chrome 窗口。
14. **开机自启等待 Tailscale MagicDNS 超时**：冷启动登录后网络与 Tailscale 客户端初始化较慢，早期 60 秒超时会导致 `MCP-Stack-AutoStart` 报错退出（`LastTaskResult: 1`）。`start-all.ps1` 已将等待 `Self.DNSName` 的重试延长至 `60 × 5s`（5 分钟），`register-task.ps1` 也为 `AtLogOn` 触发器增加了 `PT30S` 延迟。
    - **常见坑**：修改 `register-task.ps1` 后必须用**管理员权限重新执行一次**，否则 Windows 计划任务里保留的仍是旧配置（`Delay` 为空、`RestartCount: 0`），一旦某次冷启动等待超过 5 分钟就会退出且不会自动重试。可通过 `Get-ScheduledTask -TaskName 'MCP-Stack-AutoStart'` 和 `Get-ScheduledTaskInfo -TaskName 'MCP-Stack-AutoStart'` 核对 `Delay`、`RestartCount` 与 `LastTaskResult`。
