import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel

    @State private var draftConfig: BridgeConfig = BridgeConfig()
    @State private var draftAPIKey: String = ""
    @State private var showAPIKey: Bool = false
    @State private var diagnosticResult: String = ""
    @State private var isRunningDiag: Bool = false
    @State private var savedNotice: Bool = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接地址") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Bridge HTTP URL（原生 API，如局域网或公网 HTTPS）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("http://192.168.1.10:8765 或 https://xxx.ngrok.app", text: $draftConfig.bridgeBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("OpenAI Connector URL（可选，默认 8766 端口）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("http://192.168.1.10:8766", text: $draftConfig.connectorBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("公网 HTTPS 隧道地址（用于生成 MCP OAuth 参数）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("https://your-domain.ngrok.app", text: $draftConfig.publicHTTPSURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("桌面伴侣控制端 URL（可选，如 8767 端口）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("留空表示直连官方 dots-bridge", text: $draftConfig.companionBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                }

                Section("认证凭据（仅存于本机 iOS Keychain）") {
                    HStack {
                        if showAPIKey {
                            TextField("填写 bridge.toml 中的 api_key", text: $draftAPIKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                        } else {
                            SecureField("填写 bridge.toml 中的 api_key", text: $draftAPIKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Button {
                            showAPIKey.toggle()
                        } label: {
                            Image(systemName: showAPIKey ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                    }
                    Text("API Key 使用 iOS Keychain 安全加密存储，不会写入日志或配置文件。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("通信协议与路由") {
                    Picker("通信模式", selection: $draftConfig.transportMode) {
                        ForEach(TransportMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    Text(draftConfig.transportMode.descriptionText)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    HStack {
                        Text("频道 (channel)")
                        Spacer()
                        TextField("default", text: $draftConfig.channel)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    HStack {
                        Text("消费者 ID (consumer_id)")
                        Spacer()
                        TextField("dots-ios-client", text: $draftConfig.consumerId)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    HStack {
                        Text("指定 Subscription ID")
                        Spacer()
                        TextField("留空自动匹配", text: $draftConfig.subscriptionId)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("超时与断线恢复") {
                    Stepper(
                        "回复等待超时: \(Int(draftConfig.replyTimeoutSeconds)) 秒",
                        value: $draftConfig.replyTimeoutSeconds,
                        in: 30...3600,
                        step: 30
                    )
                    Stepper(
                        "轮询间隔: \(String(format: "%.1f", draftConfig.pollIntervalSeconds)) 秒",
                        value: $draftConfig.pollIntervalSeconds,
                        in: 0.5...10.0,
                        step: 0.5
                    )
                    Toggle("断线自动重连（指数退避）", isOn: $draftConfig.autoReconnect)
                }

                Section {
                    Button {
                        viewModel.saveSettings(newConfig: draftConfig, newAPIKey: draftAPIKey)
                        savedNotice = true
                        Task {
                            await viewModel.refreshStatus()
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            savedNotice = false
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Label(savedNotice ? "已保存并应用" : "保存配置", systemImage: savedNotice ? "checkmark.circle.fill" : "square.and.arrow.down")
                                .font(.headline)
                            Spacer()
                        }
                    }

                    Button {
                        viewModel.saveSettings(newConfig: draftConfig, newAPIKey: draftAPIKey)
                        isRunningDiag = true
                        Task {
                            diagnosticResult = await viewModel.runDiagnostics()
                            isRunningDiag = false
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isRunningDiag {
                                ProgressView()
                            } else {
                                Label("运行连接与订阅自检", systemImage: "stethoscope")
                            }
                            Spacer()
                        }
                    }
                    .disabled(isRunningDiag)
                }

                if !diagnosticResult.isEmpty {
                    Section("自检结果") {
                        Text(diagnosticResult)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("连接配置")
            .onAppear {
                draftConfig = viewModel.config
                draftAPIKey = viewModel.apiKey
            }
        }
    }
}
