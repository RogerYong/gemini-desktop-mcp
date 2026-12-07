# gemini-desktop-mcp

用 **Gemini App** 接入本机桌面控制（**Cua Driver**）与文件/终端能力（**Desktop Commander**）的开源配置与部署方案，覆盖 **macOS 本地直连** 与 **Windows 远程穿透** 两种模式。

## 平台与模式对比

| 维度 | macOS（[mac/README.md](mac/README.md)） | Windows（[windows/README.md](windows/README.md)） |
| --- | --- | --- |
| **接入模式** | **Local MCP**（Gemini Mac 原生直连 `stdio`） | **Remote MCP**（公网 HTTPS + OAuth 2.1） |
| **中间件** | 无（Gemini Desktop 直接拉起子进程） | `mcp-proxy` + `mcp-auth-proxy` + Tailscale Funnel |
| **可用端** | 仅限本机 Gemini Mac 桌面端 | Web / 移动端 / 任意 Gemini 客户端（经 Google 云端） |
| **目录内容** | `README.md` + `setup-local.sh` | `start-all.ps1`、`stop-stack.ps1`、`register-task.ps1`、`fetch-mcp-auth-proxy.ps1`、`servers.json` |

## 仓库结构

```text
.
├── README.md
├── LICENSE
├── mac/
│   ├── README.md                  # macOS Local MCP 零基础安装与排查指南
│   └── setup-local.sh             # 一键安装依赖、申请 TCC 权限并输出绝对路径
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
  - **macOS**：初始建议不要勾选 Gemini 客户端的 `Allow full file access`，并在验证后通过 `set_config_value` 收窄 `allowedDirectories`。
  - **Windows**：公网入口由 `mcp-auth-proxy`（OAuth 2.1 + PKCE）和随机密码保护；临时不用时可执行 `tailscale funnel reset` 切断公网暴露。
- 运行时密钥与状态（`auth-password.txt`、`auth-data/`、`logs/`、`*.exe`）均已在 `.gitignore` 中排除，切勿提交到版本库。

## License

[MIT](LICENSE)
