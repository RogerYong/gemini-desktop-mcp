# 本机 MCP 栈（Gemini App 远程调用 Windows 文件与桌面）

## 架构

```
Gemini App (Custom app)
  └─ HTTPS 443  https://<machine>.<tailnet>.ts.net  (Tailscale Funnel，TLS 终结)
       └─ mcp-auth-proxy   127.0.0.1:8443   OAuth 2.1 / PKCE(S256) / 密码登录
            └─ mcp-proxy   127.0.0.1:8080   stdio 聚合 → StreamableHTTP
                 ├─ commander  npx @wonderwhy-er/desktop-commander   (终端 + 文件 + 搜索，25 工具)
                 └─ desktop    cua-driver mcp                        (桌面 Computer Use，63 工具)
```

## 为什么必须这么搭（决策备忘）

- **必须 Funnel，不能用内网 `serve`**：Gemini 的远程 MCP 要求公网 HTTPS + Streamable HTTP + OAuth 2.1 (PKCE)，且请求由 **Google 云端**发起，不是本机发起。内网 `tailscale serve` 出不了公网，Google 侧根本连不上。
- **为什么两个代理**：`sparfenyuk/mcp-proxy` 只解决"多 stdio 聚合 + HTTP 暴露"，不做认证；
  `sigbit/mcp-auth-proxy` 只解决"补齐 OAuth 2.1 授权服务器"，不聚合 stdio。两者职责不重叠。
- **为什么 TLS 交给 Funnel**：Tailscale 负责证书签发与 443 终结，所以本地必须 `--no-auto-tls`，
  否则会和 Funnel 抢证书/端口。
- **认证状态是落盘的**：`mcp-auth-proxy` 自带本地存储（`--repository-backend` 默认 `local`），
  `auth-data/` 下有 `db`、`private_key.pem`、`secret`。它零的是"外部数据库依赖"，不是"不存盘"。
  `--data-path` 必须指向持久目录，否则每次重启授权全掉。

## 接入地址（Gemini → Settings → Connected Apps → Custom apps）

- 终端 + 文件：`https://<machine>.<tailnet>.ts.net/servers/commander/mcp`
- 桌面操作：`https://<machine>.<tailnet>.ts.net/servers/desktop/mcp`

OAuth 登录密码：见 `C:\mcp\windows\auth-password.txt`（重启不变）。

## 文件

| 路径 | 说明 |
| --- | --- |
| `C:\mcp\windows\servers.json` | named server 定义（`desktop` + `commander`） |
| `C:\mcp\windows\start-all.ps1` | 主启动脚本，默认单例，`-Restart` 强制重启 |
| `C:\mcp\windows\stop-stack.ps1` | 只停栈（普通权限可用） |
| `C:\mcp\windows\auth-password.txt` | OAuth 登录密码（自动生成，持久化） |
| `C:\mcp\auth-data\` | OAuth 客户端与 Token 持久化（重启不掉授权） |
| `C:\mcp\logs\` | `*.out.log` / `*.err.log` / `start-all.log` |
| `C:\mcp\windows\register-task.ps1` | 注册「登录时」自启的计划任务（交互式，非服务） |
| `C:\mcp\windows\fetch-mcp-auth-proxy.ps1` | 按钉住的版本拉取 `mcp-auth-proxy`，`-Check` 查新版 |

## 常用维护命令

```powershell
# 重启整套栈（改了 servers.json 后用这个）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\start-all.ps1 -Restart

# 幂等启动：两个都在跑就直接退出
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\start-all.ps1

# 停止 / 状态
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\stop-stack.ps1
Get-NetTCPConnection -State Listen -LocalPort 8080,8443

# 看报错
Get-Content C:\mcp\logs\mcp-proxy.err.log, C:\mcp\logs\mcp-auth-proxy.err.log -Tail 30

# 关闭 / 打开公网入口（需管理员）—— 已核对本机 v1.104.7 的 help
tailscale funnel reset
tailscale funnel --bg 8443
tailscale funnel status
```

> 注：`tailscale funnel reset` 是本版本 help 里明确列出的子命令（`SUBCOMMANDS: status | reset`），
> `tailscale funnel 8443 off` / `--https=443 off` 这种写法在 v1.104.7 的 help 中**没有**列出，不要依赖。

## 自检

```powershell
# OAuth 元数据：应 200 且包含 S256
curl.exe -s https://<machine>.<tailnet>.ts.net/.well-known/oauth-authorization-server

# 无 Token：应 401 且带 WWW-Authenticate
curl.exe -i -s -X POST "https://<machine>.<tailnet>.ts.net/servers/commander/mcp" `
  -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" `
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}"

# 本机带代理环境时，测自己的域名必须绕过代理，否则 TLS 握手失败
curl.exe --noproxy '*' -s https://<machine>.<tailnet>.ts.net/.well-known/oauth-authorization-server
```

## 踩坑清单（标注了验证状态）

1. **绝不能做成 Windows 服务，必须 `AtLogOn` 交互式任务**
   Session 0 隔离会让 `cua-driver` 截不到屏、碰不到桌面。已验证：任务 RunLevel=LeastPrivilege、
   LogonType=Interactive，冷启动后两个进程的 **SessionId 均为 1**。

2. **`server-filesystem` 必须显式列出盘符**（已移除该 server；此坑留档，远程客户端不发 `roots`）
   注意：**不是"不给目录就退出码 1"**。实测 `@modelcontextprotocol/server-filesystem` **2.4.2**
   不给目录时**照常启动**，打印 `Started without allowed directories - waiting for a 2025-era client
   to provide roots via MCP protocol` 并永久等待。远程客户端不发 roots，于是所有文件工具静默全废
   —— 这种"静默空目录集"比直接报错难查得多。切记在 `servers.json` 里写全盘符。

3. **三个绝对不能漏的参数**
   - `mcp-auth-proxy` 的 `--no-auto-tls`（否则和 Funnel 抢 TLS/443）
   - `mcp-auth-proxy` 的 `--data-path`（否则重启掉全部 OAuth 授权）
   - `mcp-proxy` 的 `--allowed-host` 必须含 `127.0.0.1:8080`、`localhost:8080` 和本机 `.ts.net` 域名
     实测（0.15.2）：Host 不在白名单直接返回 **`421 Invalid Host header`**，白名单内的 host 返回 200。
     经 Funnel 转发过来的是公网 `.ts.net` 域名，漏配会 421。

4. **所有进程用普通用户身份启动，不要用管理员**
   已验证的坑：上一轮把进程以管理员启动后，普通会话 `Stop-Process` 报"拒绝访问"，
   清理静默失败 → 新进程 `EADDRINUSE (10048)` 崩掉 → `Wait-Port` 被旧进程骗过，误报"启动成功"。
   现在脚本先按端口归属取 PID，再向上/向下拿整棵进程树，且启动后校验端口归属。

5. **不要用 `Start-Process -RedirectStandardOutput` 后台常驻**
   父 PowerShell 会被管道拖住不退出（实测挂了 9 分钟），父进程退出后日志还会断流。
   已改为 `cmd.exe /c "exe args > out 2> err"`，由子进程自己持有文件句柄。

6. **密码里不要出现 `%`**
   经 `cmd.exe` 启动时 `%` 会被当变量展开，密码被静默改写 → 登录必失败。

7. **本机 `HTTPS_PROXY=http://127.0.0.1:7897`**
   `curl` 走代理访问自己的 Funnel 域名会 `schannel: failed to receive handshake`。
   加 `--noproxy '*'`。`Invoke-WebRequest` 不走该环境变量，所以 PowerShell 测试正常。
   这只影响本机自测，不影响 Google 侧访问。

8. **Gemini App 账号前提（未在本机验证，来自社区经验）**
   个人版账号、目标地区开放、开启活动记录（Keep Activity）、英文界面。你的账号已跑通，仅作备忘。

9. **`mcp-server-commands` 在 Windows 上会静默丢 stdout（因此没采用）**
   它写死 `options.detached = true`。实测：`detached: true` 时经 cmd 派生的**外部 exe**（`whoami`、
   `git`、`powershell`）输出全部丢失，而 cmd 内建命令（`echo`、`dir`）正常 —— 表现为"退出码 0 + 空输出"。
   这种静默错误比报错危险：模型会以为命令成功，然后编造结果。改成 `detached: false` 即恢复正常。
   已改用 `desktop-commander`，实测 `git --version` / `whoami` / `$PSVersionTable` 都返回真实输出。

10. **`desktop-commander` 的状态在用户目录，不在本仓库**
    - 配置：`%USERPROFILE%\.claude-server-commander\config.json`
      - 默认 `telemetryEnabled: true`（已用 `set_config_value` 关闭）
      - 默认 `allowedDirectories: []` = 全盘可读写；`defaultShell` = `powershell.exe`
      - `fileWriteLineLimit: 50` / `fileReadLineLimit: 1000` 实测是**建议而非硬限制**
        （写 60 行成功、读 314 行全文都放行，只提示分块）
    - 审计：`%USERPROFILE%\.claude-server-commander\claude_tool_call.log`，**参数不脱敏**，
      每条命令原文都会落盘（可能含密码/路径），排查时注意别整篇外发
    - ⚠️ 它自带 `set_config_value`，**模型可以自己改 `allowedDirectories` / `blockedCommands`**。
      这是"AI 给自己提权"的通道，只在完全信任的场景下使用。
    - 版本钉在 `0.3.5`：`@latest` 会在每次重启静默升级，行为会漂移；升级前应先验一遍再改。

11. **`commander` 的失败不置 `isError`，退出码要第二次调用才拿得到**
    实测 `git nope` 返回了 stderr 原文，但 `isError=false`；`cmd /c exit 7` 在 `start_process` 的返回里
    看不到退出码，要再调一次 `read_process_output` 才出现 `Process completed with exit code 1`
    （**注意 7 被报成 1**，这个字段不完全可信）。
    结论：只看 `start_process` 会误判成功。让命令自己带出来最稳：`...; "EXIT=$LASTEXITCODE"`。

## 安全

全盘读写 + 命令执行 + 桌面控制是极高权限，等于把这台机器交给一个云端 AI（且公网可达）。建议：

- 临时不用就 `tailscale funnel reset` 切断公网入口，本地栈可继续跑。
- 想临时收窄权限：把 `servers.json` 里 `commander` 的 `"enabled"` 改为 `false` 再 `-Restart`，
  就只剩桌面控制；反过来只留 `commander` 也一样有效。
- 长期建议把密码登录换成 Google 登录，降低密码外泄风险：
  `--google-client-id <ID> --google-client-secret <SECRET> --google-allowed-users you@gmail.com`
- 密码是唯一门槛，别贴进聊天记录/截图。

## 版本管理

本目录是 git 仓库：`git@github.com:RogerYong/gemini-desktop-mcp.git`（分支 `main`）。

只跟踪配置与文档；**运行时状态一律 gitignore**：

| 不入库 | 原因 |
| --- | --- |
| `auth-password.txt` | OAuth 登录密码明文 |
| `auth-data/` | `private_key.pem` 是 JWT 签名私钥（泄露即可伪造 token）、`secret`、`db`（客户端与已发放 token） |
| `logs/` | 访问日志含 client_id 与请求行 |
| `*.exe` | 57 MB 二进制，改由 `fetch-mcp-auth-proxy.ps1` 按版本拉取 |

因为运行时文件被 ignore，`git status` 只会显示脚本/文档的改动 ——
**这也正是审查 Gemini 之类本地 agent 改动的唯一可靠手段**（时间戳只能说明"动过"，diff 才能说明"改了什么"）。

```powershell
git -C C:\mcp status --short          # 看谁动了什么
git -C C:\mcp diff                    # 逐行审查
git -C C:\mcp add -A; git -C C:\mcp commit -m "..."   # 确认后再提交
git -C C:\mcp push
```

## 在新机器上复刻

前提：**不要在目标机上重新"生成"脚本**。配置已经版本化，重写只会得到一份偏离基线的实现
（这也是删掉旧 `setup-prompt.md` 的原因——它教 agent 现场生成 `servers.json` / `start-all.ps1`，
很快就和仓库里的真实版本产生偏差，其中还包括一条已被实测推翻的说法）。
顺序是：装依赖 → clone → 拉二进制 → 起 → 验。

```powershell
# 1) 前置依赖
#    Node.js >= 22.12（desktop-commander 硬性要求）、Tailscale 已登录
#    Tailscale 后台需开启 MagicDNS + HTTPS Certificates
irm https://cua.ai/driver/install.ps1 | iex
cua-driver autostart kick
uv tool install mcp-proxy

# 2) 拿配置（57 MB 二进制不入库，用脚本按钉住的版本拉并校验大小）
git clone git@github.com:RogerYong/gemini-desktop-mcp.git C:\mcp
powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\fetch-mcp-auth-proxy.ps1

# 3) 起栈 + 登录自启 + 公网入口
powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\start-all.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\register-task.ps1
tailscale funnel --bg 8443      # 首次需要管理员并网页授权

# 4) 验
powershell -NoProfile -ExecutionPolicy Bypass -File C:\mcp\windows\fetch-mcp-auth-proxy.ps1 -Check
tailscale funnel status
```

域名与盘符都是**自动探测**的，换机器一般不用改 `servers.json`：

```powershell
(tailscale status --json | ConvertFrom-Json).Self.DNSName.TrimEnd('.')
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Select-Object DeviceID
```

若新机器盘符不同，改完 `servers.json` 必须 `-Restart` 才生效。

### 更硬的端到端验证（401 只证明"门在"，不证明"链通"）

完整走一遍 OAuth，再带 token 真调一次工具：

1. `POST /.idp/register` 动态注册，记下 `client_id`
2. 生成 PKCE：`code_verifier` + `code_challenge = BASE64URL(SHA256(verifier))`，method `S256`
3. `GET /.idp/auth?...` 拿登录页 → `POST /.auth/login`（表单字段 `password` 与 `rd`）
4. `POST /.idp/auth/<id>` 授权 → 从回调 URL 取 `code`
5. `POST /.idp/token`（`grant_type=authorization_code` + verifier）换 `access_token`
6. 带 `Authorization: Bearer ...` 依次调 `initialize` → `tools/list` → `tools/call`

> curl 传 JSON 必须用 `--data-binary @文件`，直接传字符串会被转义搞坏
> （症状：`Parse error: Expecting property name enclosed in double quotes: line 1 column 2`）。
