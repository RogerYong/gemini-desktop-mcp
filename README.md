# gemini-desktop-mcp

用 **Gemini App** 接入本机桌面控制（**Cua Driver**）与文件/终端能力（**Desktop Commander**）的开源配置与部署方案，覆盖 **macOS 沙盒外本地代理（Local MCP）** 与 **Windows 远程穿透（Remote MCP）** 两种模式。

## 平台与模式对比

| 维度 | macOS（[mac/README.md](mac/README.md)） | Windows（[windows/README.md](windows/README.md)） |
| --- | --- | --- |
| **接入模式** | **Local MCP**（`desktop-commander` 默认经 `mcp-proxy` 绕过宿主沙盒；`cua-driver` 原生 `stdio` 直连） | **Remote MCP**（公网 HTTPS + OAuth 2.1） |
| **中间件** | `mcp-proxy`（LaunchAgent `com.gemini.mcp-proxy` 常驻 `127.0.0.1:8080`） | `mcp-proxy` + `mcp-auth-proxy` + Tailscale Funnel |
| **可用端** | 仅限本机 Gemini Mac 桌面端 | Web / 移动端 / 任意 Gemini 客户端（经 Google 云端） |
| **目录内容** | `README.md`、`setup-local.sh`、`servers.json`、`start-proxy.sh`、`install-launchagent.sh`、`gemini_auto_allow.swift`、`gemini_auto_allow.sh` | `README.md`、`start-all.ps1`、`stop-stack.ps1`、`register-task.ps1`、`fetch-mcp-auth-proxy.ps1`、`servers.json`、`gemini_auto_allow.cs`、`gemini_auto_allow.ps1` |

## 与 Gemini 客户端内置能力的区别

Gemini Mac 桌面端已内置基础的本地文件读写、命令执行与 Computer Use 能力。日常仅在本机操作 Connected Folders 内的项目文件时，直接使用内置工具即可；本仓库中的两个 MCP 主要补齐以下场景：

| 对比维度 | Gemini 客户端内置能力 | 仓库 MCP（Desktop Commander / Cua Driver） |
| --- | --- | --- |
| **目录与进程边界** | 严格受限于当前挂载的 Connected Folders 与沙盒环境 | `desktop-commander` 可配置 `allowedDirectories` 跨目录操作，支持持久化交互式终端（REPL / 日志流） |
| **沙盒与登录态限制** | 内置命令运行在应用沙盒内，部分依赖 `trustd`/`securityd`、本地登录态或受限系统调用的 CLI（如 `ps`、macOS cgo Go 二进制）会报错 | **macOS 默认 `mcp-proxy` 模式**与 **Windows Remote MCP** 均以完整用户态运行，无宿主沙盒拦截（注意 macOS 若绕开 `mcp-proxy` 直接 `stdio` 拉起，仍会继承 Gemini App Sandbox） |
| **GUI 控制机制** | 侧重截屏与坐标点击，单步交互往返较多 | `cua-driver` 直连原生无障碍树（可读取后台被遮挡窗口），支持 `run_steps`/`run_script` 批量编排、菜单栏调用与浏览器 CDP 控制 |
| **跨端远程控制** | 仅限当前本机 Mac 客户端内使用 | 配合 `windows/` Remote MCP 方案，可从 Web / 移动端 / Mac 远程操控另一台主机 |

## 仓库结构

```text
.
├── README.md
├── LICENSE
├── mac/
│   ├── README.md                  # macOS 默认 mcp-proxy 绕过沙盒安装、防锁屏与排查指南
│   ├── setup-local.sh             # 一键安装基础依赖、申请 TCC 权限并输出绝对路径
│   ├── servers.json               # mcp-proxy 命名服务配置（托管 desktop-commander@0.3.5）
│   ├── start-proxy.sh             # 在沙盒外终端启动 mcp-proxy（127.0.0.1:8080）
│   ├── install-launchagent.sh     # 注册 macOS LaunchAgent 实现登录后自动常驻启动
│   ├── gemini_auto_allow.swift    # 原生 AXUIElement 单次遍历自动审批（多会话切换/防打断/异常暂停/解锁恢复）
│   ├── gemini_auto_allow.sh       # 自动编译并启动 gemini_auto_allow 的入口脚本
│   ├── agy_auto_resume.swift      # 原生 AXUIElement 监听 Antigravity 配额上限并在刷新后自动续跑
│   └── agy_auto_resume.sh         # 自动编译并启动 agy_auto_resume 的入口脚本
└── windows/
    ├── README.md                  # Windows Remote MCP 架构、脚本运维与踩坑清单
    ├── servers.json               # all 聚合入口 + Cua Driver + Desktop Commander 配置
    ├── aggregator.py               # 单一 /servers/all/mcp 聚合服务
    ├── start-all.ps1              # 单例启动、端口归属校验、日志轮转
    ├── stop-stack.ps1             # 进程树清理停栈
    ├── register-task.ps1          # 注册交互式 AtLogOn 计划任务（避开 Session 0）
    ├── fetch-mcp-auth-proxy.ps1   # 按钉住版本拉取并校验 mcp-auth-proxy
    ├── gemini_auto_allow.cs       # 原生 UI Automation 自动审批（多会话切换/防打断/异常暂停/解锁恢复）
    └── gemini_auto_allow.ps1      # 自动编译（内置 csc.exe）并启动 gemini_auto_allow.exe
    ├── mcp_manager.cs             # Windows 状态控制台
    └── build-mcp-manager.ps1      # 编译控制台并创建桌面快捷方式
```

## 快速开始

- **macOS（本机 Gemini Desktop，默认经 `mcp-proxy` 绕过 Sandbox）**：完整步骤见 [mac/README.md](mac/README.md)，基础安装与后台代理启动可执行：
  ```bash
  bash mac/setup-local.sh
  uv tool install mcp-proxy
  chmod +x mac/start-proxy.sh mac/install-launchagent.sh
  ./mac/install-launchagent.sh
  ```
- **Windows（Tailscale Funnel + OAuth 2.1 远程接入）**：见 [windows/README.md](windows/README.md)。
- **Windows 网络排障（Clash 关闭 TUN 时 Gemini 桌面端报网络错误）**：见 [windows/README.md](windows/README.md) 的「网络排障：Clash 关闭 TUN 时让 Gemini 走系统代理」一节。

## 安全提示

- 两个 MCP 合起来提供**文件读写 + 命令执行 + 桌面键鼠控制**的极高权限：
  - **macOS**：初始建议通过 `set_config_value` 收窄 `allowedDirectories`（若客户端提供路径权限开关也保持最小权限）；可选工具 `gemini_auto_allow` 仅建议在受控会话中开启。
  - **Windows**：公网入口由 `mcp-auth-proxy`（OAuth 2.1 + PKCE）和随机密码保护；临时不用时可执行 `tailscale funnel reset` 切断公网暴露；可选工具 `gemini_auto_allow` 仅建议在受控会话中开启。
- 运行时密钥与状态（`auth-password.txt`、`auth-data/`、`logs/`、`*.exe` 及编译产物 `mac/gemini_auto_allow`）均已在 `.gitignore` 中排除，切勿提交到版本库。

## License

[MIT](LICENSE)
