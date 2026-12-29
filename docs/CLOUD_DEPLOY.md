# 云端部署指南（免电脑 + 支持国内直连自定义域名）

由于 OpenAI Dots 需要主动向你的服务发起公网 HTTPS 请求（MCP / OAuth / Webhook），本仓库在 `deploy/` 下提供了**单端口整合容器镜像**，同时托管：

- `uezo/dots-bridge` 原生接口：`/health`、`/api/*`、`/mcp`、`/authorize`、`/token`、`/consent`、`/.well-known/*`
- OpenAI 兼容连接器：`/v1/models`、`/v1/chat/completions`（REST & SSE）、`WS /v1/responses`（含 `dots.subscribe` / `dots.push`）

这样只需**一个公网 HTTPS 域名 / 一个端口**，你的 iPhone App（`.ipa`）即可同时使用原生 Bridge API 与 OpenAI REST/SSE/WebSocket 模式。

> **关于国内直连的选区建议**
> - OpenAI Webhook 需要直接访问海外公网，且 `dots-bridge` 会校验并直连公网 IP（不走系统代理）。
> - **请将服务器部署在新加坡（`sin` / `singapore`）、日本东京（`nrt`）或美西（`lax` / `us-west1`）**，不要部署在中国大陆机房，并尽量避开香港 IP（以防 OpenAI 地区策略拦截）。
> - **绑定你自己的独立域名**（走标准 443 HTTPS 端口），国内手机日常打开 App 时直连你的域名即可，无需代理；仅首次在 `chatgpt.com/plugins` 授权和每 24 小时续订 Dot 时需要访问 ChatGPT 网页。

---

## 1. 生成独立密钥（所有方案通用）

在任意有 Python 的环境运行（或使用云平台自带的随机密钥生成）：

```bash
python deploy/generate_secrets.py
```

得到以下三个环境变量（**切勿提交到 Git**）：
- `DOTS_BRIDGE_OWNER_KEY`：OAuth 同意页 `/consent` 使用的拥有者密钥
- `DOTS_BRIDGE_API_KEY`：iPhone / Windows 客户端填写的 `API Key`
- `DOTS_BRIDGE_STORAGE_KEY`：加密 SQLite 中 Webhook 回调信息的 Fernet 密钥（**务必长期保存，更换会导致无法读取旧订阅**）

---

## 2. 四种海外云部署方式

### 方式 A：Railway（手机浏览器操作最省心）
1. 登录 [Railway](https://railway.app/) -> **New Project** -> **Deploy from GitHub repo** -> 选择 `Justintunsday/dots-bridge-client`。
2. 在 Settings 中确认 Dockerfile Path 为 `deploy/Dockerfile`（参考 [deploy/railway.toml](../deploy/railway.toml)），**Replicas 保持为 1**。
3. 在 **Volumes** 中添加一个持久化磁盘，挂载路径填写 `/data`。
4. 在 **Variables** 中填入：
   - `DOTS_BRIDGE_OWNER_KEY`、`DOTS_BRIDGE_API_KEY`、`DOTS_BRIDGE_STORAGE_KEY`
   - `PUBLIC_BASE_URL`：填 Railway 分配的 `https://xxx.up.railway.app`，或你绑定的自定义域名 `https://dots.你的域名.com`（不填时会自动读取 `RAILWAY_PUBLIC_DOMAIN`）
   - `REDIRECT_URI`：首次可留空，去 ChatGPT 插件页拿到精确回调地址后再填入并重新部署
5. 在 **Networking** 绑定你的自定义域名（推荐国内直连），并在部署地区选择 **Singapore / US West**。

### 方式 B：Fly.io（东京 `nrt` 延迟低，适合国内直连）
```bash
# 修改 deploy/fly.toml 中的 app 名称后执行：
fly volumes create dots_data --region nrt --size 1
fly secrets set \
  DOTS_BRIDGE_OWNER_KEY="..." \
  DOTS_BRIDGE_API_KEY="..." \
  DOTS_BRIDGE_STORAGE_KEY="..." \
  PUBLIC_BASE_URL="https://你的域名"
fly certs add 你的域名   # 按提示在 DNS 添加 A/AAAA 或 CNAME
fly deploy --config deploy/fly.toml
```

### 方式 C：Render Blueprint（新加坡 `singapore` 区域）
仓库已附带 [deploy/render.yaml](../deploy/render.yaml)，在 Render 控制台选择 **New -> Blueprint**，连接 `Justintunsday/dots-bridge-client`，填入三个密钥与 `PUBLIC_BASE_URL` 即可自动创建带 1 GB `/data` 持久化磁盘的单实例服务。

### 方式 D：Google Cloud Run（需连接本对话的 Google Cloud 插件）
如果你选择在当前对话连接个人 Google 账号的 Google Cloud 插件，可直接部署本镜像：
- 将容器端口设为 `8080`（`deploy/server.py` 会自动读取 `PORT` 环境变量）。
- 建议 `--min-instances=1 --max-instances=1`（确保 Webhook 投递队列常驻且单实例运行）。
- 注意：Cloud Run 默认容器盘在实例重建时会重置，**SQLite 使用 WAL 模式，不建议直接挂 GCS FUSE**；长期稳定使用建议搭配持久化块存储（Fly.io / Railway / Render / VPS）或后续将 OAuth/订阅存储切换为持久化数据库。

### 方式 E：海外 VPS + Docker Compose + Caddy 自动 HTTPS
```bash
git clone https://github.com/Justintunsday/dots-bridge-client.git
cd dots-bridge-client/deploy
cp Caddyfile.example Caddyfile   # 把 dots.example.com 改成你的域名
# 写入 .env（不要提交到 Git）：
# PUBLIC_BASE_URL=https://dots.你的域名.com
# DOTS_BRIDGE_OWNER_KEY=...
# DOTS_BRIDGE_API_KEY=...
# DOTS_BRIDGE_STORAGE_KEY=...
docker compose --profile caddy up -d --build
```
Caddy 会自动申请并续签 Let's Encrypt HTTPS 证书，`flush_interval -1` 保障 SSE/WebSocket 无缓冲转发。

---

## 3. 部署完成后的 3 步连接

1. **检查服务健康**：浏览器访问 `https://你的域名/health`，看到 `{"status":"ok"}` 即启动成功。
2. **完成 ChatGPT MCP OAuth 授权**：
   - 在 `https://chatgpt.com/plugins` 新建自定义 MCP Server，URL 填 `https://你的域名/mcp`，认证选 **OAuth**。
   - 把页面显示的精确 **OAuth Callback URL** 填入云平台的 `REDIRECT_URI` 环境变量并**重新部署 / 重启**。
   - 回到 ChatGPT 按客户端「服务与订阅」页提示填写 `Client ID: dots-bridge`、Client Secret 留空、`none` 认证、`events:read messages:reply`，在 `/consent` 页输入 `DOTS_BRIDGE_OWNER_KEY`。
   - 向 Dot 发送标准订阅指令，确认订阅成功。
3. **配置 iPhone App (`DotsBridge-iOS.ipa`)**：
   - **Bridge HTTP URL**：`https://你的域名`
   - **OpenAI Connector URL**：`https://你的域名`（单端口镜像已同时路由 `/v1/*`）
   - **公网 HTTPS 隧道地址**：`https://你的域名`
   - **API Key**：填入 `DOTS_BRIDGE_API_KEY`
   - 点击 **保存配置 -> 运行连接与订阅自检**，确认 `/health` 与 `/api/subscriptions` 均通过即可开始对话！
