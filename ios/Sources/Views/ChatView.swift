import SwiftUI
import UIKit

struct ChatView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @State private var showClearAlert = false
    @State private var copiedToast: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                statusHeader
                Divider()
                messageList
                Divider()
                composerBar
            }
            .navigationTitle("Dots 对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu {
                        ForEach(TransportMode.allCases) { mode in
                            Button {
                                viewModel.switchTransportMode(mode)
                            } label: {
                                if viewModel.config.transportMode == mode {
                                    Label(mode.displayName, systemImage: "checkmark")
                                } else {
                                    Text(mode.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                            Text(viewModel.config.transportMode.shortName)
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            if viewModel.receiverState == .disconnected {
                                viewModel.startReceiver()
                            } else {
                                viewModel.stopReceiver()
                            }
                        } label: {
                            Label(
                                viewModel.receiverState == .disconnected ? "启动接收器" : "停止接收器",
                                systemImage: viewModel.receiverState == .disconnected ? "play.circle" : "stop.circle"
                            )
                        }
                        Button {
                            Task { await viewModel.refreshStatus() }
                        } label: {
                            Label("刷新连接与订阅状态", systemImage: "arrow.clockwise")
                        }
                        Button {
                            UIPasteboard.general.string = viewModel.exportChatHistory()
                            showToast("已复制聊天记录")
                        } label: {
                            Label("复制聊天记录", systemImage: "doc.on.doc")
                        }
                        Divider()
                        Button(role: .destructive) {
                            showClearAlert = true
                        } label: {
                            Label("清空本地记录", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .overlay(alignment: .top) {
                if let toast = copiedToast {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 2)
                        .padding(.top, 8)
                }
            }
            .alert("清空本地聊天记录", isPresented: $showClearAlert) {
                Button("取消", role: .cancel) {}
                Button("仅清空界面记录", role: .destructive) {
                    viewModel.clearChatHistory(resetDedup: false)
                }
                Button("清空记录并重置去重缓存", role: .destructive) {
                    viewModel.clearChatHistory(resetDedup: true)
                }
            } message: {
                Text("清空仅影响本设备显示，不会删除 Bridge 服务端 SQLite 数据。")
            }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(viewModel.receiverState.displayText)
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundColor(.secondary)
                    Text("订阅 \(viewModel.subscriptions.count)")
                        .font(.caption)
                        .foregroundColor(viewModel.subscriptions.isEmpty ? .orange : .green)
                    if viewModel.currentCursor > 0 {
                        Text("· 游标 #\(viewModel.currentCursor)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Text("频道: \(viewModel.config.channel)  |  消费者: \(viewModel.config.consumerId)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                if viewModel.receiverState == .disconnected {
                    viewModel.startReceiver()
                } else {
                    viewModel.stopReceiver()
                }
            } label: {
                Text(viewModel.receiverState == .disconnected ? "连接" : "断开")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(viewModel.receiverState == .disconnected ? Color.accentColor : Color.secondary.opacity(0.18))
                    .foregroundColor(viewModel.receiverState == .disconnected ? .white : .primary)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
    }

    private var statusDotColor: Color {
        switch viewModel.receiverState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .error: return .red
        case .disconnected: return viewModel.bridgeHealthy == true ? .blue : .gray
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if viewModel.messages.isEmpty {
                    emptyStateView
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(viewModel.messages) { entry in
                            ChatBubbleRow(
                                entry: entry,
                                onResumeCheck: { reqId in
                                    Task { await viewModel.resumeCheckRequest(requestId: reqId) }
                                },
                                onCopy: { text in
                                    UIPasteboard.general.string = text
                                    showToast("已复制到剪贴板")
                                }
                            )
                            .id(entry.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
            .onChange(of: viewModel.messages.count) { _ in
                if let last = viewModel.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 48)
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 42))
                .foregroundColor(.accentColor)
            Text("Dots Bridge 独立客户端")
                .font(.headline)
            Text("直接通过 dots-bridge 与已授权的 OpenAI Dot 双向通信，不依赖 ChatGPT 网页或 WebView。")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(alignment: .leading, spacing: 6) {
                Label("先在「配置」页填入 Bridge 地址与 API Key", systemImage: "1.circle")
                Label("在「服务与订阅」页确认 Dot 已完成 OAuth 与事件订阅", systemImage: "2.circle")
                Label("发送消息后将区分「已入队/Webhook接收」与「Dot 真实回复」", systemImage: "3.circle")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(14)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(12)
            .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("向 Dot 发送消息（支持等待期间继续发新消息）", text: $viewModel.inputText, axis: .vertical)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(18)

            Button {
                Task { await viewModel.sendCurrentInput() }
            } label: {
                if viewModel.isSending {
                    ProgressView()
                        .frame(width: 34, height: 34)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                }
            }
            .disabled(viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isSending)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(UIColor.systemBackground))
    }

    private func showToast(_ text: String) {
        copiedToast = text
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedToast == text {
                copiedToast = nil
            }
        }
    }
}

private struct ChatBubbleRow: View {
    let entry: ChatEntry
    let onResumeCheck: (String) -> Void
    let onCopy: (String) -> Void

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        HStack {
            if entry.role == .user { Spacer(minLength: 36) }

            VStack(alignment: entry.role == .user ? .trailing : .leading, spacing: 5) {
                headerBadge

                Text(entry.text)
                    .font(.body)
                    .foregroundColor(entry.role == .user ? .white : .primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(bubbleBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(bubbleBorderColor, lineWidth: entry.role == .progress || entry.role == .push || entry.role == .cancel ? 1 : 0)
                    )
                    .cornerRadius(14)
                    .contextMenu {
                        Button {
                            onCopy(entry.text)
                        } label: {
                            Label("复制内容", systemImage: "doc.on.doc")
                        }
                        if let reqId = entry.requestId {
                            Button {
                                onCopy(reqId)
                            } label: {
                                Label("复制 request_id", systemImage: "number")
                            }
                        }
                    }

                metadataFooter
            }

            if entry.role != .user { Spacer(minLength: 36) }
        }
    }

    @ViewBuilder
    private var headerBadge: some View {
        HStack(spacing: 6) {
            switch entry.role {
            case .user:
                Text("我")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
            case .progress:
                Label("任务进度 (progress)", systemImage: "hourglass")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.orange)
            case .reply:
                Label("Dot 最终回复 (reply)", systemImage: "checkmark.bubble.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.green)
            case .push:
                Label("Dot 主动推送 (push)", systemImage: "bell.badge.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.purple)
            case .cancel:
                Label("请求取消 (cancel)", systemImage: "xmark.octagon.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.red)
            case .system:
                Label("系统提示", systemImage: "info.circle")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
            }

            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private var bubbleBackground: Color {
        switch entry.role {
        case .user: return .accentColor
        case .progress: return Color.orange.opacity(0.10)
        case .reply: return Color(UIColor.secondarySystemBackground)
        case .push: return Color.purple.opacity(0.10)
        case .cancel: return Color.red.opacity(0.08)
        case .system: return Color.gray.opacity(0.12)
        }
    }

    private var bubbleBorderColor: Color {
        switch entry.role {
        case .progress: return Color.orange.opacity(0.35)
        case .push: return Color.purple.opacity(0.35)
        case .cancel: return Color.red.opacity(0.35)
        default: return .clear
        }
    }

    @ViewBuilder
    private var metadataFooter: some View {
        VStack(alignment: entry.role == .user ? .trailing : .leading, spacing: 3) {
            if entry.role == .user {
                HStack(spacing: 6) {
                    if let delivery = entry.deliveryStatus {
                        Text(delivery.displayName)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(deliveryColor(delivery).opacity(0.14))
                            .foregroundColor(deliveryColor(delivery))
                            .clipShape(Capsule())
                    }
                    if let reply = entry.replyStatus {
                        Text(reply.displayName)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(replyColor(reply).opacity(0.14))
                            .foregroundColor(replyColor(reply))
                            .clipShape(Capsule())
                    }
                }
                if let err = entry.deliveryError, !err.isEmpty {
                    Text("错误: \(err)")
                        .font(.caption2)
                        .foregroundColor(.red)
                }
                if let reqId = entry.requestId, entry.replyStatus == .timedOutClient || entry.replyStatus == .pending {
                    Button {
                        onResumeCheck(reqId)
                    } label: {
                        Label("查询最新状态 (\(String(reqId.prefix(12)))...)", systemImage: "arrow.clockwise")
                            .font(.caption2)
                    }
                }
            }

            HStack(spacing: 8) {
                if let reqId = entry.requestId {
                    Text("req: \(String(reqId.prefix(16)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if let seq = entry.sequence {
                    Text("seq: #\(seq)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if entry.acked == true {
                    Text("ACK")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.green)
                }
            }
        }
    }

    private func deliveryColor(_ status: DeliveryStatus) -> Color {
        switch status {
        case .accepted: return .blue
        case .queued, .delivering: return .orange
        case .failed, .cancelled: return .red
        case .unknown: return .secondary
        }
    }

    private func replyColor(_ status: ReplyStatus) -> Color {
        switch status {
        case .replied: return .green
        case .pending: return .orange
        case .timedOutClient: return .purple
        case .expired, .cancelled: return .red
        case .unknown: return .secondary
        }
    }
}
