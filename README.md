# Dots Bridge 独立客户端 (iOS IPA + Windows 11 桌面端)

基于开源项目 [uezo/dots-bridge](https://github.com/uezo/dots-bridge) 构建的独立客户端，用于在不依赖 ChatGPT 网页、WebView 或界面自动化的前提下，通过 `dots-bridge` 与用户授权连接的 OpenAI Dot 进行真实、稳定的双向通信。

> 本项目为非官方客户端，与 OpenAI 无隶属关系。严格保留并遵循原项目 [uezo/dots-bridge](https://github.com/uezo/dots-bridge) 的 MIT 许可证与版权声明。

## 架构概览

```text
+---------------------------+        HTTPS / LAN HTTP / WS        +-----------------------------+
| iOS 独立客户端 (.ipa)     | <---------------------------------> | 宿主机 (Windows/macOS/Linux) |
| - 原生 Bridge HTTP API    |                                     | - uezo/dots-bridge (:8765)  |
| - OpenAI REST / SSE / WS  |                                     | - OpenAI Connector (:8766)  |
| - Keychain 安全存 API Key |                                     | - 可选伴侣控制 API (:8767)   |
+---------------------------+                                     | - ngrok/cloudflared HTTPS   |
                                                                  +--------------+--------------+
+---------------------------+                                                    |
| Windows 11 独立桌面端     | <---- 直接复用 AsyncBridgeClient -----------------+ | MCP OAuth +
| - 一键启停 Bridge/隧道    |                                                    | MCP Events Webhook
| - 中文聊天与调试日志界面   |                                                    v
+---------------------------+                                         +---------------------+
                                                                      |    OpenAI Dots      |
                                                                      +---------------------+
```

## 核心特性

- **零网页/零 WebView/零替代 LLM**：完全直连 `dots-bridge`，所有回复均来自用户授权连接的真实 Dot。
- **双端交付**：
  - **iOS 客户端 (`ios/`)**：原生 SwiftUI (iOS 16+)，支持通过 GitHub Actions 编译为 `DotsBridge-iOS.ipa`。
  - **Windows 11 / 跨平台桌面端 (`desktop/`)**：直接复用 `uezo/dots-bridge` 的 `AsyncBridgeClient`、`Settings`、`create_app`、`create_openai_connector`，内置本地 Bridge / OpenAI Connector / HTTPS 隧道管理与可选远程伴侣控制服务。
- **完整协议覆盖**：
  - 原生 Bridge API (`/health`, `/api/subscriptions`, `/api/messages`, `/api/messages/{id}`, `/api/messages/{id}/responses`, `/api/received`, `/api/consumers/{id}`, `/api/consumers/{id}/ack`)
  - OpenAI 兼容接口（REST `POST /v1/chat/completions`、SSE 流式与 `dots_bridge.kind`、Responses WebSocket `WS /v1/responses` + `dots.subscribe` / `dots.push` / `dots.push.ack`）
- **严格状态区分**：绝不将 HTTP 202 入队或 Webhook `accepted` 误判为 Dot 已回复；明确区分 `delivery_status` 与 `reply_status`。
- **四种消息类型**：完整支持并差异化渲染 `progress`、`reply`、`push`、`cancel`。
- **稳定性与安全**：按 `message.id` 去重、持久化 `consumer_id` 游标、指数退避断线重连、按 `request_id` 恢复查询（超时不盲目重发）、Keychain 安全存储、调试日志自动脱敏。

## 快速开始

详见：
- [云端部署指南（免电脑 + 支持国内直连自定义域名）](docs/CLOUD_DEPLOY.md)
- [安装与使用指南](docs/INSTALL_AND_USAGE.md)
- [iOS 界面、消息动效与设备验收](docs/IOS_FRONTEND.md)
- [通信验证与测试报告](docs/TEST_REPORT.md)

## 许可证

MIT License — 详见 [LICENSE](LICENSE)，保留原项目 `Copyright (c) 2026 uezo` 版权声明。
