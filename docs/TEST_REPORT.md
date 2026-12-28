# 通信可行性验证与测试报告

> **诚实声明**：本报告严格区分「已在真实本地 `dots-bridge` + `OpenAI Connector` 进程上实测通过的链路」与「需要用户本人登录 ChatGPT 完成 MCP OAuth 与 Dot 授权后才能执行的云端联调步骤」。**严禁且绝未使用任何模拟回复冒充 OpenAI 云端 Dot 的真实测试结果。**

## 1. 上游 `uezo/dots-bridge` 基线验证

- **源码版本**：`uezo/dots-bridge` `v0.6.0`（完整阅读了 `src/dots_bridge/`、`docs/reference.md`、`README.md`、`examples/` 及 `tests/`）
- **运行环境**：Python 3.12.16 / FastMCP 4.2.11 / MCP SDK 2.4.1 / Starlette 1.11.2 / Uvicorn 0.58.0
- **单元测试结果**：`pytest -q` -> **680 passed, 1 skipped (42.81s)**

## 2. 本客户端真实 Socket 集成测试（本地真实 Bridge + Connector 进程）

测试文件：[desktop/tests/test_end_to_end_bridge.py](../desktop/tests/test_end_to_end_bridge.py)

在真实启动的 `uvicorn` (`dots-bridge` + `create_openai_connector`) 与真实 SQLite 数据库上验证了以下场景（`pytest -v` -> **3 passed in 7.31s**）：

| 测试项 | 协议 / 路径 | 验证结果 | 说明 |
| --- | --- | --- | --- |
| 服务健康检查与鉴权 | `GET /health`, `GET /api/subscriptions`, `Bearer` | 通过 | 正确校验 Bearer Key；无订阅时 `POST /api/messages` 返回 `409 no_subscription` |
| 严格区分入队、Webhook 接收与 Dot 回复 | `POST /api/messages` -> `GET /api/messages/{id}` | 通过 | HTTP 202 返回 `delivery_status=queued, reply_status=pending`；Webhook 返回 200 后为 `delivery_status=accepted, reply_status=pending`，绝不误判为已回复 |
| 四类消息与异步收发 | `progress` / `reply` / `push` / `cancel` | 通过 | `AsyncBridgeClient` 后台消费并按 `sequence` 确认 `POST /api/consumers/{id}/ack` |
| 多轮对话与请求替代取消 | `cancel_request(request_id, superseded_by)` | 通过 | 旧请求标记 `cancelled` 并关联 `superseded_by`，新请求正常返回最终回复 |
| Bridge 重启恢复与去重 | 停止并重启 `uvicorn` 复用同一 SQLite | 通过 | `consumer_id` 游标持久化恢复，不重放已确认历史、不漏收重启后的新 `push` |
| OpenAI 兼容 REST | `POST /v1/chat/completions` (`stream=false`) | 通过 | 返回 `X-Dots-Request-ID` 与最终回答 |
| OpenAI 兼容 SSE | `POST /v1/chat/completions` (`stream=true`) | 通过 | 正确解析 `dots_bridge.kind=progress` 与 `reply` 分帧及 `[DONE]` |
| OpenAI Responses WebSocket + 主动推送 | `WS /v1/responses` + `dots.subscribe` / `dots.push` / `dots.push.ack` | 通过 | 同时接收 `phase="commentary"` 进度、`phase="final_answer"` 最终回复与 `dots.push` 主动推送并完成 ACK |
| iOS 伴侣控制 API 与日志脱敏 | `/control/status`, `redact_secrets` | 通过 | 无 Key/错误 Key 返回 401；日志自动脱敏 `api_key`、`owner_key` 和 `Bearer` 凭据 |

## 3. iOS 原生客户端 XCTest 与 IPA 构建验证

- iOS 单元测试位于 [ios/Tests/DotsBridgeTests.swift](../ios/Tests/DotsBridgeTests.swift)，覆盖：
  - 4 种消息类型 JSON 解码（`progress` / `reply` / `push` / `cancel`）
  - `delivery_status=accepted` 与 `reply_status=pending` 严格分离
  - OpenAI REST 取消帧、SSE 分帧与错误解析
  - WebSocket `dots.subscribed` / `dots.push` / `commentary` 进度 / `final_answer` 回复解析
  - 调试日志凭据脱敏与按 `message.id` 持久化去重
- 由 GitHub Actions (`macos-15` + Xcode 16 + XcodeGen) 自动执行 `xcodebuild test` 并编译打包 `DotsBridge-iOS.ipa`。

## 4. 待用户完成的真实 OpenAI 云端 Dot 端到端验收清单

由于 MCP OAuth 授权与 Dot 事件订阅必须由用户本人在已登录的 ChatGPT 账号中完成（无法在本沙盒内代登用户账号），请在安装 `.ipa` / Windows 客户端并启动宿主机 Bridge + 公网 HTTPS 隧道后，按以下清单逐项验收：

- [ ] **步骤 1**：宿主机启动 `dots-bridge serve` 与公网 HTTPS 隧道（`ngrok` / `cloudflared`），在客户端自检 `/health` 通过。
- [ ] **步骤 2**：在 `https://chatgpt.com/plugins` 完成自定义 MCP Server OAuth 注册（填写 `redirect_uri` 并重启 Bridge，在 `/consent` 输入 `owner_key`）。
- [ ] **步骤 3**：向 Dot 发送标准订阅指令，在客户端「服务与订阅」页确认 `/api/subscriptions` 出现活跃订阅。
- [ ] **步骤 4**：在独立客户端（iOS IPA 或 Windows 桌面端）发送真实测试消息，观察状态从 `queued -> accepted (pending)` 变为收到真实 `reply`。
- [ ] **步骤 5**：测试长任务进度更新（`report_progress`）、多轮对话及 Dot 主动推送（`send_to_app`）。
- [ ] **步骤 6**：**完全关闭 ChatGPT 网页 / App 聊天界面**后，再次从独立客户端发送消息，验证仍能收到 Dot 真实回复。
- [ ] **步骤 7**：重启 Bridge 或断开客户端网络后恢复，验证 `consumer_id` 游标续传、无重复消息；测试订阅过期后客户端是否明确提示 `409 no_subscription`。

## 5. 常见通信失败排查维度

若云端联调失败，可结合客户端「调试日志」按以下 4 类原因定位：

1. **授权问题**：`/authorize` 或 `/token` 报错，多为 `bridge.toml` 中 `redirect_uri` 与 ChatGPT 插件注册页不完全一致，或误将 `owner_key` 填入 OAuth Client Secret。
2. **订阅 / 服务端限制**：发送返回 `409 no_subscription` 说明尚未让 Dot 调用 `events/subscribe` 或订阅已过 24 小时 TTL；若 `delivery_status=accepted` 但长期 `reply_status=pending`，说明 OpenAI Webhook 已接收入队，但 Dot 尚未调用 `reply_to_app`（需检查 Dot 侧提示词、工具扫描或 OpenAI 服务端异步调度延迟）。
3. **网络与隧道问题**：公网隧道断开、TLS 证书异常或宿主机防火墙阻断局域网访问（检查 `host="0.0.0.0"` 与 `NSLocalNetworkUsageDescription` 权限）。
4. **客户端代码 / 协议问题**：检查「调试日志」中的 HTTP 状态码、`request_id`、`sequence` 及 `consumer_id` 是否存在 `409 consumer_channel_conflict`（同一 `consumer_id` 不可切换不同 `channel`）。
