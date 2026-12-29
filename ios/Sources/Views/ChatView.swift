import SwiftUI
import UIKit

struct ChatView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @Binding var selected: BridgeTab
    @State private var showClearAlert = false
    @State private var searching = false
    @State private var destination: String?
    @State private var detailID: String?
    @State private var toast: String?
    @State private var expanded = false
    @State private var inputFrame = CGRect.zero
    @State private var sendOrigin = CGRect.zero
    @FocusState private var composing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon
    @AppStorage("bridge.motion") private var motion = SendMotion.spring

    private var hasText: Bool {
        !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var stopped: Bool { viewModel.receiverState == .disconnected }
    private var transition: Animation? { reduced || motion == .fade ? nil : motion.vertical }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if expanded {
                    connectionPanel.transition(reduced ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
                ZStack {
                    ChatWallpaper()
                    ChatTimeline(viewModel: viewModel, destination: $destination, sendOrigin: sendOrigin,
                                 details: { detailID = $0 }, copy: { copy($0) })
                    if viewModel.messages.isEmpty {
                        welcome
                    }
                }
                composer
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { modeMenu }
                ToolbarItem(placement: .principal) { title }
                ToolbarItem(placement: .navigationBarTrailing) { actions }
            }
            .overlay(alignment: .top) {
                if let toast { BridgeToast(text: toast) }
            }
            .animation(.easeOut(duration: 0.2), value: toast)
            .task(id: toast) {
                guard toast != nil else { return }
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                toast = nil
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
                Text("仅影响本设备，不会删除 Bridge 服务端数据。重置去重缓存后可能再次收到历史消息。")
            }
            .sheet(isPresented: $searching) {
                MessageSearch(viewModel: viewModel) { id in
                    searching = false
                    destination = id
                }
            }
            .sheet(isPresented: Binding(get: { detailID != nil }, set: { if !$0 { detailID = nil } })) {
                if let entry = viewModel.messages.first(where: { $0.id == detailID }) {
                    MessageDetails(entry: entry) { id in
                        Task { await viewModel.resumeCheckRequest(requestId: id) }
                    }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
            }
            .onChange(of: selected) { tab in
                if tab != .chat { composing = false }
            }
        }
    }

    private var title: some View {
        Button {
            withAnimation(transition) { expanded.toggle() }
        } label: {
            HStack(spacing: 7) {
                DotAvatar(size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text("Dot").font(.headline)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    HStack(spacing: 4) {
                        Circle().fill(viewModel.receiverState.color).frame(width: 7, height: 7)
                        Text(viewModel.receiverState.shortTitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .lineLimit(1)
            .foregroundStyle(.primary)
        }
        .buttonStyle(BridgePress())
        .accessibilityHint("展开或收起连接信息")
    }

    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(viewModel.receiverState.displayText, systemImage: "antenna.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(stopped ? "连接" : "断开", action: toggleReceiver)
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }
            Text("频道 \(viewModel.config.channel) · 订阅 \(viewModel.subscriptions.count)")
            Text("\(viewModel.config.consumerId) · 游标 #\(viewModel.currentCursor)").monospaced()
            Button("查看服务与订阅") { selected = .services }.font(.subheadline)
        }
        .font(.caption).padding(.horizontal).padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private var modeMenu: some View {
        Menu {
            Picker("通信模式", selection: Binding(get: { viewModel.config.transportMode },
                                              set: { viewModel.switchTransportMode($0) })) {
                ForEach(TransportMode.allCases) { Text($0.displayName).tag($0) }
            }
        } label: {
            HStack(spacing: 3) {
                Text(viewModel.config.transportMode.shortName).font(.subheadline.weight(.medium))
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
        }
        .accessibilityLabel("通信模式，\(viewModel.config.transportMode.displayName)")
    }

    private var actions: some View {
        Menu {
            Button { searching = true } label: { Label("搜索消息", systemImage: "magnifyingglass") }
            Button(action: toggleReceiver) {
                Label(stopped ? "启动接收器" : "停止接收器", systemImage: stopped ? "play.circle" : "stop.circle")
            }
            Button { Task { await viewModel.refreshStatus() } } label: {
                Label("刷新连接与订阅状态", systemImage: "arrow.clockwise")
            }
            Button { copy(viewModel.exportChatHistory()) } label: {
                Label("复制聊天记录", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) { showClearAlert = true } label: {
                Label("清空本地记录", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle").accessibilityLabel("对话操作")
        }
    }

    private var welcome: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 12) {
                DotAvatar(size: 74).shadow(color: palette.ink.opacity(0.22), radius: 12, y: 6)
                Text("Dots Bridge").font(.title2.bold())
                if viewModel.apiKey.isEmpty {
                    Text("填写 Bridge 地址和 API Key，\n连接已授权的 Dot。")
                    Button("配置连接") { selected = .settings }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                } else {
                    Text("在「服务」中确认频道订阅后，\n就可以向 Dot 发送消息。")
                    Button("查看服务与订阅") { selected = .services }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                }
            }
            .multilineTextAlignment(.center).font(.subheadline)
            .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
            Button(viewModel.apiKey.isEmpty ? "配置连接" : "查看服务与订阅") {
                selected = viewModel.apiKey.isEmpty ? .settings : .services
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
        .padding()
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Button {
                if composing { composing = false } else { searching = true }
            } label: {
                Image(systemName: composing ? "keyboard.chevron.compact.down" : "magnifyingglass")
                    .font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel(composing ? "收起键盘" : "搜索消息")
            TextField("发消息给 Dot", text: $viewModel.inputText, axis: .vertical)
                .lineLimit(1...6)
                .focused($composing)
                .background {
                    GeometryReader { field in
                        Color.clear.preference(key: ComposerFrame.self, value: field.frame(in: .global))
                    }
                }
                .onPreferenceChange(ComposerFrame.self) { inputFrame = $0 }
                .padding(.horizontal, 15).padding(.vertical, 10)
                .frame(minHeight: 44)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(palette.tint.opacity(composing ? 0.55 : 0.14)))
                .animation(.easeOut(duration: 0.16), value: composing)

            Button {
                if viewModel.apiKey.isEmpty { selected = .settings; return }
                sendOrigin = inputFrame
                Task { await viewModel.sendCurrentInput() }
            } label: {
                ZStack {
                    Circle().fill(palette.gradient)
                    if viewModel.isSending {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.up").font(.title3.bold())
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(hasText || reduced || motion == .fade ? 0 : 40))
                    }
                }
                .frame(width: 40, height: 40)
                .opacity(hasText || viewModel.isSending ? 1 : 0.46)
                .scaleEffect(hasText || reduced || motion == .fade ? 1 : 0.85)
                .frame(width: 44, height: 44)
                .animation(transition, value: hasText)
            }
            .disabled(!hasText || viewModel.isSending)
            .accessibilityLabel(viewModel.apiKey.isEmpty ? "配置连接后发送" : "发送消息")
        }
        .buttonStyle(BridgePress())
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(.bar)
    }

    private func toggleReceiver() {
        if stopped {
            if viewModel.apiKey.isEmpty { selected = .settings } else { viewModel.startReceiver() }
        } else {
            viewModel.stopReceiver()
        }
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        toast = "已复制到剪贴板"
    }
}

private struct MessageSearch: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    let select: (String) -> Void
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let results = viewModel.messages.reversed().filter { $0.matches(query) }
        NavigationStack {
            List(results) { entry in
                Button { select(entry.id) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Label(entry.role.title, systemImage: entry.role.icon)
                            Spacer()
                            Text(entry.timestamp.formatted(date: .numeric, time: .shortened))
                                .foregroundStyle(.secondary)
                        }.font(.caption)
                        Text(entry.text).foregroundStyle(.primary).lineLimit(3)
                    }
                }
            }
            .overlay {
                if results.isEmpty { Text("没有匹配的消息").foregroundStyle(.secondary) }
            }
            .navigationTitle("搜索消息").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "内容、请求 ID 或消息 ID")
            .toolbar { Button("取消") { dismiss() } }
        }
    }
}

private struct ComposerFrame: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
