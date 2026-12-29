import SwiftUI

enum BridgePalette: String, CaseIterable {
    case lagoon, iris, jade

    var title: String {
        switch self {
        case .lagoon: return "海蓝"
        case .iris: return "鸢紫"
        case .jade: return "松绿"
        }
    }

    var tint: Color {
        switch self {
        case .lagoon: return Color(uiColor: .systemBlue)
        case .iris: return Color(uiColor: .systemIndigo)
        case .jade: return Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.29, green: 0.9, blue: 0.77, alpha: 1)
                : UIColor(red: 0, green: 0.47, blue: 0.4, alpha: 1)
        })
        }
    }

    var ink: Color {
        switch self {
        case .lagoon: return Color(red: 0.025, green: 0.34, blue: 0.77)
        case .iris: return Color(red: 0.33, green: 0.22, blue: 0.74)
        case .jade: return Color(red: 0.01, green: 0.39, blue: 0.35)
        }
    }

    var highlight: Color {
        switch self {
        case .lagoon: return .cyan
        case .iris: return .purple
        case .jade: return .mint
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: [highlight, ink], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

enum SendMotion: String, CaseIterable {
    case spring, bezier, fade

    var title: String {
        switch self {
        case .spring: return "弹簧"
        case .bezier: return "平滑"
        case .fade: return "淡入"
        }
    }

    // Timing references in docs/IOS_FRONTEND.md. The horizontal motion settles first.
    var vertical: Animation {
        switch self {
        case .spring: return .interpolatingSpring(stiffness: 300, damping: 26)
        case .bezier: return .timingCurve(0.19919, 0.01064, 0.27921, 0.91025, duration: 0.3)
        case .fade: return .easeOut(duration: 0.16)
        }
    }

    var horizontal: Animation {
        switch self {
        case .spring: return .interpolatingSpring(stiffness: 400, damping: 40).speed(2)
        case .bezier: return .timingCurve(0.23, 1, 0.32, 1, duration: 0.3)
        case .fade: return vertical
        }
    }
}

struct DotAvatar: View {
    var size: CGFloat
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon

    var body: some View {
        ZStack {
            Circle().fill(palette.gradient)
            Circle().stroke(.white.opacity(0.55), lineWidth: size * 0.027)
                .frame(width: size * 0.59)
            Circle().fill(.white).frame(width: size * 0.26)
            Circle().fill(.white).frame(width: size * 0.16)
                .offset(x: size * 0.21, y: -size * 0.21)
            Circle().fill(.white).frame(width: size * 0.11)
                .offset(x: -size * 0.26, y: size * 0.14)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ChatWallpaper: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon
    @AppStorage("bridge.pattern") private var pattern = true
    private let glyphs = ["paperplane", "sparkles", "moon.stars", "bubble.left", "bolt", "heart", "cloud", "star"]

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            LinearGradient(colors: [palette.highlight.opacity(0.23), palette.tint.opacity(0.13),
                                    palette.highlight.opacity(0.09), palette.ink.opacity(0.21)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if pattern {
                Canvas { context, size in
                    let symbols = glyphs.map { context.resolve(Image(systemName: $0)) }
                    for row in 0...Int(size.height / 58) {
                        for col in 0...Int(size.width / 64) {
                            var cell = context
                            let n = col * 7 + row * 3
                            cell.translateBy(x: CGFloat(col * 64 + (row.isMultiple(of: 2) ? 12 : 44)),
                                             y: CGFloat(row * 58 + 14))
                            cell.rotate(by: .degrees(Double(n % 5) * 13 - 26))
                            cell.draw(symbols[n % symbols.count], at: .zero)
                            cell.fill(Path(ellipseIn: CGRect(x: 22, y: 22, width: 3, height: 3)), with: .foreground)
                        }
                    }
                }
                .foregroundStyle(scheme == .dark ? Color.white : palette.ink)
                .opacity(scheme == .dark ? 0.055 : 0.085)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct BridgePress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.76 : 1)
            .scaleEffect(configuration.isPressed && !reduced ? 0.91 : 1)
            .animation(reduced ? nil : .spring(response: 0.27, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct BridgeToast: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.1), radius: 8, y: 3)
            .padding(.top, 8)
            .allowsHitTesting(false)
    }
}

extension ReceiverConnectionState {
    var color: Color {
        switch self {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .error: return .red
        case .disconnected: return .secondary
        }
    }

    var shortTitle: String {
        switch self {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .reconnecting: return "重新连接中"
        case .error: return "接收异常"
        case .disconnected: return "未连接"
        }
    }
}
