import SwiftUI

@main
struct DotsBridgeApp: App {
    @StateObject private var viewModel = DotsBridgeViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
        }
    }
}

enum BridgeTab { case chat, services, settings, logs }

struct ContentView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @State private var selected: BridgeTab = .chat
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon

    var body: some View {
        TabView(selection: $selected) {
            ChatView(viewModel: viewModel, selected: $selected)
                .tabItem { Label("对话", systemImage: "bubble.left.and.bubble.right.fill") }
                .tag(BridgeTab.chat)
            BridgeControlView(viewModel: viewModel)
                .tabItem { Label("服务", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(BridgeTab.services)
            SettingsView(viewModel: viewModel)
                .tabItem { Label("配置", systemImage: "gearshape.fill") }
                .tag(BridgeTab.settings)
            DebugLogView(logger: viewModel.logger)
                .tabItem { Label("日志", systemImage: "waveform.path.ecg") }
                .tag(BridgeTab.logs)
        }
        .tint(palette.tint)
    }
}
