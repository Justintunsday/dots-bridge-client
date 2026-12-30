# 安装与使用文档

## 1. 准备工作

OpenAI Dots 通过 **公网 HTTPS MCP 服务 + OAuth 2.0 + MCP Events Webhook** 与外部应用通信。由于 iOS 应用沙盒无法作为常驻公网 HTTPS MCP 服务器，需要在一台常驻宿主机（Windows 11 / macOS / Linux / VPS）上运行 `dots-bridge` 与公网 HTTPS 隧道，随后通过 **iOS 客户端 (.ipa)** 或 **Windows 11 桌面客户端 (.exe)** 进行独立双向通信。

## 2. 安装与启动宿主机 Bridge 服务

### 方式 A：使用 Windows 11 桌面客户端（推荐）

1. 从本仓库 GitHub Releases 下载 `DotsBridge-Windows.exe`（或源码运行 `pip install -e ./desktop && dots-bridge-desktop`）。
2. 打开「连接配置」页，填写公网 HTTPS 域名（如 `https://your-domain.ngrok.app`），点击 **初始化/生成 bridge.toml**。
3. 切换到「Bridge 服务与订阅」页：
   - 点击 **启动 Bridge (:8765)**
   - 按需点击 **启动 OpenAI Connector (:8766)**（若要测试 REST/SSE/WebSocket 模式）
   - 选择 `ngrok` 或 `cloudflared` 并点击 **启动隧道**
   - 若要让 iOS 客户端远程启停宿主机服务，可点击 **启动 iOS 远程伴侣控制 (:8767)**

### 方式 B：使用官方 `dots-bridge` CLI

```bash
git clone https://github.com/uezo/dots-bridge.git
cd dots-bridge
python -m pip install -e .
dots-bridge init --public-url https://YOUR-DOMAIN.ngrok.app
dots-bridge serve
# 另开终端启动隧道与可选 OpenAI Connector：
ngrok http 8765 --url https://YOUR-DOMAIN.ngrok.app
dots-bridge connector openai
```

> 若从局域网内的 iPhone 访问宿主机上的 Bridge，可在 `bridge.toml` 中将 `host` 设为 `"0.0.0.0"`，启动 Connector 时加 `--host 0.0.0.0`，或直接让 iOS 客户端访问公网 HTTPS 隧道地址 `https://YOUR-DOMAIN.ngrok.app`。

## 3. 完成 ChatGPT MCP OAuth 授权与 Dot 事件订阅（需用户手动操作）

1. 打开 [ChatGPT Plugins 页面](https://chatgpt.com/plugins)，新建自定义 MCP Server，填入 `https://YOUR-DOMAIN.ngrok.app/mcp`，认证方式选择 **OAuth**。
2. 复制页面显示的精确 **OAuth Callback URL**，粘贴到宿主机的 `bridge.toml` -> `redirect_uri` 中，然后 **重启 Bridge 服务**。
3. 在 ChatGPT 中填写以下参数并连接（客户端的「服务与订阅」页提供一键复制）：
   - **OAuth client**: Predefined / manually registered
   - **Client ID**: `dots-bridge`
   - **Client secret**: 留空（切勿填 `owner_key`）
   - **Token endpoint authentication method**: `none`
   - **Scopes**: `events:read messages:reply`
   - **Authorization URL**: `https://YOUR-DOMAIN.ngrok.app/authorize`
   - **Token URL**: `https://YOUR-DOMAIN.ngrok.app/token`
4. 浏览器跳转到 Bridge 的 `/consent` 同意页面时，输入 `bridge.toml` 中的 `owner_key` 完成授权。
5. 授权完成后，打开你的 Dot 对话框，发送标准订阅指令（客户端内可一键复制）：
   > Check the dots-bridge connection with get_current_user, then subscribe to app.message.created with channel="default". ...
6. 回到客户端「服务与订阅」页点击刷新，确认 `/api/subscriptions` 显示至少 1 条活跃订阅。

## 4. 安装与配置 iOS 客户端 (.ipa)

1. 从本仓库 **GitHub Releases (`latest-ipa`)** 或 **GitHub Actions -> Build iOS IPA -> Artifacts** 下载 `DotsBridge-iOS.ipa`。
2. 使用 TrollStore、AltStore、SideStore、Sideloadly 或自签工具安装到 iPhone / iPad（iOS 16+）。
3. 打开 App -> 底部 **配置** 标签：
   - 填写 **Bridge HTTP URL**（如 `https://YOUR-DOMAIN.ngrok.app` 或局域网 `http://192.168.x.x:8765`）
   - 如需测试 OpenAI 兼容接口，填写 **OpenAI Connector URL**（如 `http://192.168.x.x:8766`）
   - 填入 `bridge.toml` 中的 `api_key`（将安全保存于 iOS Keychain）
   - 点击右上角 **保存**，或在页面底部点击 **保存并运行连接自检**
4. 切换到 **对话** 标签，点顶部 Dot 头像后选择「连接」，或在右上角菜单选择「启动接收器」，即可关闭 ChatGPT 界面，直接在独立客户端中与 Dot 双向对话。

更多操作见 [iOS 界面与动效](IOS_FRONTEND.md)。

## 5. 安全注意事项

- `bridge.toml`、`data/*.sqlite3`、OAuth 凭据与 `api_key` 均已加入 `.gitignore`，切勿提交到任何 Git 仓库。
- 调试日志会自动脱敏 `api_key`、`owner_key` 与 `Bearer` Token。
