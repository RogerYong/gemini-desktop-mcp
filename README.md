# gemini-desktop-mcp

用 **Gemini App** 接入本机桌面控制（**Cua Driver**）与文件/终端能力（**Desktop Commander**）的开源配置与部署方案，覆盖 **macOS 本地直连** 与 **Windows 远程穿透** 两种模式。

## 平台与模式对比

| 维度 | macOS（[mac/README.md](mac/README.md)） | Windows（[windows/README.md](windows/README.md)） |
| --- | --- | --- |
| **接入模式** | **Local MCP**（Gemini Mac 原生直连 `stdio`） | **Remote MCP**（公网 HTTPS + OAuth 2.1） |
| **中间件** | 无（Gemini Desktop 直接拉起子进程） | `mcp-proxy` + `mcp-auth-proxy` + Tailscale Funnel |
| **可用端** | 仅限本机 Gemini Mac 桌面端 | Web / 移动端 / 任意 Gemini 客户端（经 Google 云端） |
| **目录内容** | `README.md` + `setup-local.sh` | `start-all.ps1`、`stop-stack.ps1`、`register-task.ps1`、`fetch-mcp-auth-proxy.ps1`、`servers.json` |

## 与 Gemini 客户端内置能力的区别

Gemini Mac 桌面端已内置基础的本地文件读写、命令执行与 Computer Use 能力。日常仅在本机操作 Connected Folders 内的项目文件时，直接使用内置工具即可；本仓库中的两个 MCP 主要补齐以下三类场景：

| 对比维度 | Gemini 客户端内置能力 | 仓库 MCP（Desktop Commander / Cua Driver） |
| --- | --- | --- |
| **目录与进程边界** | 严格受限于当前挂载的 Connected Folders 与沙盒环境 | `desktop-commander` 可配置 `allowedDirectories` 跨目录操作，支持持久化交互式终端（REPL / 日志流） |
| **沙盒与登录态限制** | 内置命令运行在应用沙盒内，部分依赖 `trustd`/`securityd`、本地登录态或受限系统调用的 CLI（如 `ps`、macOS cgo Go 二进制）会报错 | **Windows Remote MCP** 或 **macOS 沙盒外 `mcp-proxy` 模式** 以完整用户态运行，无宿主沙盒拦截；注意 macOS 若直接以 `stdio` 子进程直连，仍会继承 Gemini App Sandbox |
| **GUI 控制机制** | 侧重截屏与坐标点击，单步交互往返较多 | `cua-driver` 直连原生无障碍树（可读取后台被遮挡窗口），支持 `run_steps`/`run_script` 批量编排、菜单栏调用与浏览器 CDP 控制 |
| **跨端远程控制** | 仅限当前本机 Mac 客户端内使用 | 配合 `windows/` Remote MCP 方案，可从 Web / 移动端 / Mac 远程操控另一台主机 |

## 仓库结构

```text
.
├── README.md
├── LICENSE
├── mac/
│   ├── README.md                  # macOS Local MCP 零基础安装、沙盒绕过与排查指南
│   ├── setup-local.sh             # 一键安装依赖、申请 TCC 权限并输出绝对路径
│   ├── servers.json               # mcp-proxy 命名服务配置（与 windows/servers.json 一致）
│   ├── start-proxy.sh             # 在沙盒外终端启动 mcp-proxy（127.0.0.1:8080）
│   ├── install-launchagent.sh     # 注册 macOS LaunchAgent 实现登录后自动常驻启动
│   ├── gemini_auto_allow.swift    # 原生 AXUIElement 自动审批工具弹窗（支持多会话切换）
│   └── gemini_auto_allow.sh       # 自动编译并启动 gemini_auto_allow 的入口脚本
└── windows/
    ├── README.md                  # Windows Remote MCP 架构、脚本运维与踩坑清单
    ├── servers.json               # cua-driver + desktop-commander@0.3.5 配置
    ├── start-all.ps1              # 单例启动、端口归属校验、日志轮转
    ├── stop-stack.ps1             # 进程树清理停栈
    ├── register-task.ps1          # 注册交互式 AtLogOn 计划任务（避开 Session 0）
    └── fetch-mcp-auth-proxy.ps1   # 按钉住版本拉取并校验 mcp-auth-proxy
```

## 快速开始

- **macOS（本机 Gemini Desktop 直连）**：见 [mac/README.md](mac/README.md)，或直接运行：
  ```bash
  bash mac/setup-local.sh
  ```
- **Windows（Tailscale Funnel + OAuth 2.1 远程接入）**：见 [windows/README.md](windows/README.md)。

## 安全提示

- 两个 MCP 合起来提供**文件读写 + 命令执行 + 桌面键鼠控制**的极高权限：
  - **macOS**：若所用客户端版本提供路径权限开关，初始建议保持最小权限，并在验证后通过 `set_config_value` 收窄 `allowedDirectories`。
  - **Windows**：公网入口由 `mcp-auth-proxy`（OAuth 2.1 + PKCE）和随机密码保护；临时不用时可执行 `tailscale funnel reset` 切断公网暴露。
- 运行时密钥与状态（`auth-password.txt`、`auth-data/`、`logs/`、`*.exe`）均已在 `.gitignore` 中排除，切勿提交到版本库。

## License

[MIT](LICENSE)
