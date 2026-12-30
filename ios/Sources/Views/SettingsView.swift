import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon
    @AppStorage("bridge.motion") private var motion = SendMotion.spring
    @AppStorage("bridge.pattern") private var pattern = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @State private var draftConfig = BridgeConfig()
    @State private var draftAPIKey = ""
    @State private var showAPIKey = false
    @State private var diagnosticResult = ""
    @State private var running = false
    @State private var saved = false
    @State private var loaded = false
    @State private var advanced = false
    @State private var previewID = UUID()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        DotAvatar(size: 56)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Dots Bridge").font(.title3.bold())
                            Text(draftConfig.channel).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(draftConfig.transportMode.shortName)
                            .font(.caption.bold()).foregroundStyle(palette.tint)
                            .padding(7).background(palette.tint.opacity(0.1), in: Capsule())
                    }
                    .padding(.vertical, 4)
                }
                connection
                routing
                appearance
                Section {
                    DisclosureGroup(isExpanded: $advanced) {
                        address("公网 HTTPS 隧道", "https://your-domain.ngrok.app", $draftConfig.publicHTTPSURL)
                        address("桌面伴侣控制端", "http://192.168.1.10:8767", $draftConfig.companionBaseURL)
                        field("消费者 ID", "dots-ios-client", $draftConfig.consumerId)
                        field("订阅 ID", "自动匹配", $draftConfig.subscriptionId)
                        Stepper("等待回复 \(Int(draftConfig.replyTimeoutSeconds)) 秒",
                                value: $draftConfig.replyTimeoutSeconds, in: 30...3600, step: 30)
                        Stepper("轮询间隔 \(String(format: "%.1f", draftConfig.pollIntervalSeconds)) 秒",
                                value: $draftConfig.pollIntervalSeconds, in: 0.5...10, step: 0.5)
                        Toggle("断线自动重连", isOn: $draftConfig.autoReconnect)
                    } label: {
                        Label("高级连接配置", systemImage: "slider.horizontal.3")
                    }
                }
                Section {
                    Button { save(diagnose: true) } label: {
                        HStack {
                            Label("保存并运行连接自检", systemImage: "stethoscope")
                            Spacer()
                            if running { ProgressView() }
                        }
                    }
                    .disabled(running)
                    if !diagnosticResult.isEmpty {
                        Text(diagnosticResult).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("配置")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { save(diagnose: false) }.bold().disabled(running)
                }
            }
            .onAppear {
                if !loaded {
                    draftConfig = viewModel.config
                    draftAPIKey = viewModel.apiKey
                    loaded = true
                }
            }
            .onChange(of: viewModel.config.transportMode) { mode in draftConfig.transportMode = mode }
            .onChange(of: viewModel.config.publicHTTPSURL) { url in
                if draftConfig.publicHTTPSURL.isEmpty { draftConfig.publicHTTPSURL = url }
            }
            .onChange(of: phase) { if $0 != .active { showAPIKey = false } }
            .onDisappear { showAPIKey = false }
            .overlay(alignment: .top) {
                if saved { BridgeToast(text: "已应用连接配置") }
            }
            .animation(.easeOut(duration: 0.2), value: saved)
            .task(id: saved) {
                guard saved else { return }
                do { try await Task.sleep(nanoseconds: 1_600_000_000) } catch { return }
                saved = false
            }
        }
    }

    private var connection: some View {
        Section {
            address("Bridge HTTP", "http://192.168.1.10:8765", $draftConfig.bridgeBaseURL)
            address("OpenAI Connector（可选）", "http://192.168.1.10:8766", $draftConfig.connectorBaseURL)
            HStack {
                Image(systemName: "key.fill").foregroundStyle(palette.tint)
                Group {
                    if showAPIKey {
                        TextField("API Key", text: $draftAPIKey)
                    } else {
                        SecureField("API Key", text: $draftAPIKey)
                    }
                }
                .font(.body.monospaced())
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button { showAPIKey.toggle() } label: {
                    Image(systemName: showAPIKey ? "eye.slash" : "eye").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showAPIKey ? "隐藏密钥" : "显示密钥")
            }
        } header: {
            Text("连接")
        } footer: {
            Text("填写 bridge.toml 中的 api_key。密钥仅保存在本机钥匙串中。")
        }
    }

    private var routing: some View {
        Section {
            Picker(selection: $draftConfig.transportMode) {
                ForEach(TransportMode.allCases) { Text($0.displayName).tag($0) }
            } label: { Label("协议", systemImage: "arrow.triangle.branch") }
            field("频道", "default", $draftConfig.channel)
        } header: {
            Text("通信")
        } footer: {
            Text(draftConfig.transportMode.descriptionText)
        }
    }

    private var appearance: some View {
        Section {
            HStack {
                Text("主题色")
                Spacer()
                ForEach(BridgePalette.allCases, id: \.self) { item in
                    Button {
                        withAnimation(reduced ? nil : .easeInOut(duration: 0.25)) { palette = item }
                    } label: {
                        Circle().fill(item.gradient).frame(width: 32, height: 32)
                            .overlay {
                                if palette == item {
                                    Image(systemName: "checkmark").bold().foregroundStyle(.white)
                                }
                            }
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(BridgePress())
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(item == palette ? .isSelected : [])
                }
            }
            Toggle("聊天壁纸图案", isOn: $pattern)
            Picker("消息动效", selection: $motion) {
                ForEach(SendMotion.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(reduced)
            .onChange(of: motion) { _ in previewID = UUID() }
            VStack(spacing: 0) {
                MessageBubble(entry: ChatEntry(id: "preview", role: .user, text: "你好，Dot！", timestamp: Date()),
                              tail: true, highlighted: false, arriving: true,
                              motion: reduced ? .fade : motion, origin: .zero,
                              details: {}, refresh: { _ in }, copy: { _ in })
                    .id(previewID)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .padding(18)
                    .background(ChatWallpaper())
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Button { previewID = UUID() } label: {
                    Label("重播消息动效", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
            }
            .padding(.top, 6)
        } header: {
            Text("对话外观")
        } footer: {
            Text(reduced ? "系统已开启「减弱动态效果」，消息将使用淡入。" : "外观更改立即生效。")
        }
    }

    private func address(_ name: String, _ hint: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.caption.weight(.medium)).foregroundStyle(palette.tint)
            TextField(hint, text: value).keyboardType(.URL).accessibilityLabel(name)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        .padding(.vertical, 3)
    }

    private func field(_ name: String, _ hint: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(name).fixedSize()
            TextField(hint, text: value).multilineTextAlignment(.trailing).accessibilityLabel(name)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }

    private func save(diagnose: Bool) {
        showAPIKey = false
        viewModel.saveSettings(newConfig: draftConfig, newAPIKey: draftAPIKey)
        saved = true
        diagnosticResult = ""
        if diagnose {
            running = true
            Task {
                diagnosticResult = await viewModel.runDiagnostics()
                running = false
            }
        } else {
            Task { await viewModel.refreshStatus() }
        }
    }
}
