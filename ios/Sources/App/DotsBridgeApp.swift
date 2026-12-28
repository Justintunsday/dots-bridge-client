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

struct ContentView: View {
    @ObservedObject var viewModel: DotsBridgeViewModel

    var body: some View {
        TabView {
            ChatView(viewModel: viewModel)
                .tabItem {
                    Label("对话", systemImage: "bubble.left.and.bubble.right")
                }

            BridgeControlView(viewModel: viewModel)
                .tabItem {
                    Label("服务与订阅", systemImage: "antenna.radiowaves.left.and.right")
                }

            SettingsView(viewModel: viewModel)
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }

            DebugLogView(logger: viewModel.logger)
                .tabItem {
                    Label("调试日志", systemImage: "terminal")
                }
        }
    }
}
