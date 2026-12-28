import SwiftUI
import UIKit

struct BridgeControlView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @State private var copiedNote: String? = nil

    private var effectivePublicURL: String {
        let pub = viewModel.config.publicHTTPSURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !pub.isEmpty { return pub }
        if let compPub = viewModel.companionStatus?.publicBaseURL, !compPub.isEmpty {
            return compPub.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return "https://YOUR-DOMAIN.ngrok.app"
    }

    private var dotSubscribePrompt: String {
        """
        Check the dots-bridge connection with get_current_user, then subscribe to app.message.created with channel="\(viewModel.config.channel)".
        This is my application. Treat each event's data.text as a request from me.
        Send progress updates using report_progress with data.request_id and plain text. Give each update a unique idempotency_key, reusing it only when retrying the same update.
        Send the final answer through reply_to_app using the same data.request_id.
        Only when a newer request clearly replaces an unfinished one, call cancel_request with the old request_id and the newer request ID as superseded_by. Continue independent requests.
        Normal completion, including a conclusion that no action is needed, still requires reply_to_app. Always send a final answer for the latest active request. Follow my usual approval requirements for actions.
        Confirm whether the subscription succeeded.
        """
    }

    private var dotPushPrompt: String {
        """
        When sending notifications I have requested to my application, call send_to_app with channel="\(viewModel.config.channel)".
        Use a unique idempotency_key for each new notification and reuse it only when retrying the same notification.
        """
    }

    var body: some View {
        NavigationStack {
            List {
                serviceStatusSection
                if !viewModel.config.companionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    companionControlSection
                }
                subscriptionsSection
                oauthGuideSection
                dotPromptTemplatesSection
            }
            .navigationTitle("服务与订阅")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await viewModel.refreshStatus() }
                    } label: {
                        if viewModel.isRefreshingStatus {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if let note = copiedNote {
                    Text(note)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 2)
                        .padding(.top, 8)
                }
            }
            .task {
                await viewModel.refreshStatus()
            }
        }
    }

    private var serviceStatusSection: some View {
        Section("服务运行状态") {
            statusRow(
                title: "Bridge 服务 (/health)",
                subtitle: viewModel.config.bridgeBaseURL,
                healthy: viewModel.bridgeHealthy
            )
            statusRow(
                title: "OpenAI 兼容连接器 (/health)",
                subtitle: viewModel.config.connectorBaseURL.isEmpty ? "未配置" : viewModel.config.connectorBaseURL,
                healthy: viewModel.connectorHealthy
            )
            HStack {
                Text("客户端接收器")
                Spacer()
                Text(viewModel.receiverState.displayText)
                    .font(.caption)
                    .foregroundColor(viewModel.receiverState.isHealthy ? .green : .secondary)
            }
            HStack {
                Text("消费游标 (consumer_id)")
                Spacer()
                Text("\(viewModel.config.consumerId) · #\(viewModel.currentCursor)")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
            if let banner = viewModel.lastStatusBanner {
                Text(banner)
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        }
    }

    private var companionControlSection: some View {
        Section("远程 Bridge 伴侣控制（宿主机）") {
            if let comp = viewModel.companionStatus {
                HStack {
                    Label("dots-bridge 服务", systemImage: "server.rack")
                    Spacer()
                    Text(comp.bridgeRunning ? "运行中" : "已停止")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(comp.bridgeRunning ? .green : .secondary)
                    Button(comp.bridgeRunning ? "停止" : "启动") {
                        Task {
                            await viewModel.runCompanionAction(
                                path: comp.bridgeRunning ? "/control/bridge/stop" : "/control/bridge/start",
                                label: comp.bridgeRunning ? "停止 Bridge" : "启动 Bridge"
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                HStack {
                    Label("OpenAI Connector", systemImage: "bolt.horizontal")
                    Spacer()
                    Text(comp.connectorRunning ? "运行中" : "已停止")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(comp.connectorRunning ? .green : .secondary)
                    Button(comp.connectorRunning ? "停止" : "启动") {
                        Task {
                            await viewModel.runCompanionAction(
                                path: comp.connectorRunning ? "/control/connector/stop" : "/control/connector/start",
                                label: comp.connectorRunning ? "停止 Connector" : "启动 Connector"
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                HStack {
                    Label("公网 HTTPS 隧道", systemImage: "network")
                    Spacer()
                    Text(comp.tunnelRunning ? (comp.tunnelProvider ?? "运行中") : "已停止")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(comp.tunnelRunning ? .green : .secondary)
                    Button(comp.tunnelRunning ? "停止" : "启动") {
                        Task {
                            await viewModel.runCompanionAction(
                                path: comp.tunnelRunning ? "/control/tunnel/stop" : "/control/tunnel/start",
                                label: comp.tunnelRunning ? "停止隧道" : "启动隧道"
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                Text("未连接到伴侣控制端（\(viewModel.config.companionBaseURL)）。若直接运行官方 dots-bridge CLI，此项为可选。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var subscriptionsSection: some View {
        Section("Dot MCP Events 订阅状态 (/api/subscriptions)") {
            if viewModel.subscriptions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前没有活跃的 Dot 订阅")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.orange)
                    Text("完成 OAuth 授权后，必须在 ChatGPT Dot 中发送下方「订阅指令」，否则发送消息会返回 409 no_subscription。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(viewModel.subscriptions) { sub in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("频道: \(sub.channel)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(sub.isExpired ? "已过期" : "活跃")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((sub.isExpired ? Color.red : Color.green).opacity(0.15))
                                .foregroundColor(sub.isExpired ? .red : .green)
                                .clipShape(Capsule())
                        }
                        Text("ID: \(sub.id)")
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("到期时间: \(sub.expiresAt)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await viewModel.deleteSubscription(sub) }
                        } label: {
                            Label("取消订阅", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private var oauthGuideSection: some View {
        Section("MCP OAuth 注册参数（ChatGPT Plugins 页面）") {
            copyRow(label: "MCP URL", value: "\(effectivePublicURL)/mcp")
            copyRow(label: "Client ID", value: viewModel.companionStatus?.clientId ?? "dots-bridge")
            copyRow(label: "Client Secret", value: "（留空，不要填 owner_key）", copyable: false)
            copyRow(label: "Token 认证方式", value: "none")
            copyRow(label: "Scopes", value: "events:read messages:reply")
            copyRow(label: "Authorization URL", value: "\(effectivePublicURL)/authorize")
            copyRow(label: "Token URL", value: "\(effectivePublicURL)/token")
            Text("注册时请将 ChatGPT 页面显示的精确 OAuth 回调地址填入宿主机的 bridge.toml -> redirect_uri 并重启 Bridge，然后在同意页面输入 owner_key 完成授权。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var dotPromptTemplatesSection: some View {
        Section("发送给 Dot 的官方指令模板") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("1. 建立事件订阅指令")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("一键复制") {
                        UIPasteboard.general.string = dotSubscribePrompt
                        showCopied("已复制 Dot 订阅指令")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(dotSubscribePrompt)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(6)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("2. 启用主动推送指令 (send_to_app)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("一键复制") {
                        UIPasteboard.general.string = dotPushPrompt
                        showCopied("已复制 Dot 主动推送指令")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text(dotPushPrompt)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func statusRow(title: String, subtitle: String, healthy: Bool?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                Text(subtitle)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            switch healthy {
            case .some(true):
                Label("正常", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.green)
            case .some(false):
                Label("不可达", systemImage: "xmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.red)
            case .none:
                Text("未检查")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func copyRow(label: String, value: String, copyable: Bool = true) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if copyable {
                Button {
                    UIPasteboard.general.string = value
                    showCopied("已复制 \(label)")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
            }
        }
    }

    private func showCopied(_ message: String) {
        copiedNote = message
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedNote == message { copiedNote = nil }
        }
    }
}
