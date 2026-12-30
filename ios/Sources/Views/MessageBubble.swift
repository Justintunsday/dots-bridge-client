import SwiftUI

private struct BubbleShape: Shape {
    let outgoing: Bool
    let tail: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let radius = min(18, min(w, h) / 2)
        var p = Path()
        p.move(to: CGPoint(x: radius, y: 0))
        p.addLine(to: CGPoint(x: w - radius, y: 0))
        p.addQuadCurve(to: CGPoint(x: w, y: radius), control: CGPoint(x: w, y: 0))
        p.addLine(to: CGPoint(x: w, y: h - radius))
        if tail {
            p.addCurve(to: CGPoint(x: w + 5, y: h - 1),
                       control1: CGPoint(x: w, y: h - 7), control2: CGPoint(x: w, y: h - 4))
            p.addQuadCurve(to: CGPoint(x: w - 6, y: h - 4), control: CGPoint(x: w, y: h))
            p.addQuadCurve(to: CGPoint(x: w - radius, y: h), control: CGPoint(x: w - 10, y: h))
        } else {
            p.addQuadCurve(to: CGPoint(x: w - radius, y: h), control: CGPoint(x: w, y: h))
        }
        p.addLine(to: CGPoint(x: radius, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - radius), control: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: radius))
        p.addQuadCurve(to: CGPoint(x: radius, y: 0), control: .zero)
        p.closeSubpath()
        return outgoing ? p : p.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0))
    }
}

struct MessageBubble: View {
    let entry: ChatEntry
    let tail: Bool
    let highlighted: Bool
    let arriving: Bool
    let motion: SendMotion
    let origin: CGRect
    let details: () -> Void
    let refresh: (String) -> Void
    let copy: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon

    private var outgoing: Bool { entry.role == .user }
    private var accent: Color {
        switch entry.role {
        case .cancel: return .red
        case .progress: return .orange
        case .push: return .purple
        default: return palette.tint
        }
    }

    private var background: Color {
        if !outgoing { return Color(uiColor: .secondarySystemGroupedBackground) }
        return scheme == .dark ? palette.ink : Color(uiColor: .systemBackground)
    }

    private var secondary: Color {
        if !outgoing { return .secondary }
        return scheme == .dark ? .white.opacity(0.86) : palette.ink
    }

    var body: some View {
        Group {
            if entry.role == .system {
                VStack(spacing: 3) {
                    Text(entry.text).multilineTextAlignment(.center)
                    Text(entry.timestamp, style: .time).foregroundStyle(.secondary)
                }
                .font(.footnote)
                .padding(.vertical, 6).padding(.horizontal, 12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .frame(maxWidth: .infinity)
                .onTapGesture(perform: details)
            } else {
                HStack(spacing: 0) {
                    if outgoing { Spacer(minLength: typeSize.isAccessibilitySize ? 8 : 38) }
                    BubbleWidth { bubble }
                        .modifier(MessageArrival(arriving: arriving, outgoing: outgoing, motion: motion, origin: origin))
                    if !outgoing { Spacer(minLength: typeSize.isAccessibilitySize ? 8 : 38) }
                }
            }
        }
        .accessibilityAction(named: Text("消息详情"), details)
        .contextMenu {
            Button { copy(entry.text) } label: { Label("复制内容", systemImage: "doc.on.doc") }
            if let id = entry.requestId {
                Button { copy(id) } label: { Label("复制 request_id", systemImage: "number") }
            }
            Button(action: details) { Label("消息详情", systemImage: "info.circle") }
        }
        .padding(.vertical, 2)
        .background(Color.yellow.opacity(highlighted ? 0.32 : 0), in: RoundedRectangle(cornerRadius: 16))
    }

    private var bubble: some View {
        let shape = BubbleShape(outgoing: outgoing, tail: tail)
        return VStack(alignment: .leading, spacing: 4) {
            if !outgoing {
                Label(entry.role.title, systemImage: entry.role.icon)
                    .font(.caption.weight(.bold)).foregroundStyle(accent)
            }
            Text(entry.text).font(.body).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(outgoing && scheme == .dark ? Color.white : Color.primary)
                .onTapGesture(perform: details)
            if let error = entry.deliveryError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(Color.red)
                    .padding(6).background(.background, in: RoundedRectangle(cornerRadius: 8))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { metadata }.fixedSize()
                VStack(alignment: .trailing, spacing: 2) { metadata }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(reduced ? nil : .easeOut(duration: 0.2), value: entry.replyStatus)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background {
            shape.fill(background)
                .onTapGesture(perform: details)
                .overlay(shape.fill(palette.highlight.opacity(outgoing && scheme == .light ? 0.19 : 0)).allowsHitTesting(false))
                .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
        }
    }

    @ViewBuilder private var metadata: some View {
        if outgoing {
            if let status = entry.deliveryLabel { Text(status) }
            if let reply = entry.replyLabel {
                if entry.canRefresh, let id = entry.requestId {
                    Button { refresh(id) } label: {
                        Label(reply, systemImage: "arrow.clockwise").padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查询最新状态，\(reply)")
                } else {
                    Text(reply)
                }
            }
        } else if entry.acked == true {
            Text("ACK")
        }
        Text(entry.timestamp, style: .time).monospacedDigit()
        if outgoing && entry.replyStatus == .replied {
            Image(systemName: "checkmark.circle.fill").transition(.scale.combined(with: .opacity))
        }
    }
}

struct MessageDetails: View {
    let entry: ChatEntry
    let refresh: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(entry.role.title) {
                    Text(entry.text).textSelection(.enabled)
                    Text(entry.timestamp.formatted(date: .long, time: .standard)).font(.footnote)
                }
                Section("状态") {
                    if let mode = entry.transportMode { LabeledContent("协议", value: mode.displayName) }
                    if let d = entry.deliveryStatus { LabeledContent("投递", value: d.displayName) }
                    if let r = entry.replyStatus { LabeledContent("回复", value: r.displayName) }
                    if let ack = entry.acked { LabeledContent("ACK", value: ack ? "已确认" : "未确认") }
                    if let error = entry.deliveryError { Text(error).foregroundStyle(.red) }
                    if entry.canRefresh, let id = entry.requestId {
                        Button("查询最新状态") { refresh(id) }
                    }
                }
                Section("标识符") {
                    identifier("request_id", entry.requestId)
                    identifier("event_id", entry.eventId)
                    identifier("message_id", entry.bridgeMessageId)
                    identifier("sequence", entry.sequence.map { String($0) })
                    identifier("superseded_by", entry.supersededBy)
                    identifier("本地 ID", entry.id)
                }
            }
            .navigationTitle("消息详情").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }

    @ViewBuilder private func identifier(_ name: String, _ value: String?) -> some View {
        if let value {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.footnote.monospaced()).textSelection(.enabled)
            }
        }
    }
}

// Let a short message hug its contents while long text wraps inside the available column.
private struct BubbleWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let bubble = subviews.first else { return .zero }
        let width = min(540, proposal.width ?? 540, bubble.sizeThatFits(.unspecified).width)
        return bubble.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

// State belongs to the stable message ID. Only animate an insertion, never a recycled history row.
private struct MessageArrival: ViewModifier {
    let outgoing: Bool
    let motion: SendMotion
    let origin: CGRect
    @State private var pending: Bool
    @State private var x: CGFloat = 0
    @State private var y: CGFloat = 0
    @State private var scaleProgress: Double = 1
    @State private var opacity: Double

    init(arriving: Bool, outgoing: Bool, motion: SendMotion, origin: CGRect) {
        self.outgoing = outgoing
        self.motion = motion
        self.origin = origin
        _pending = State(initialValue: arriving)
        _opacity = State(initialValue: arriving ? 0 : 1)
    }

    func body(content: Content) -> some View {
        content
            .modifier(SendPulse(progress: scaleProgress))
            .offset(x: x, y: y)
            .opacity(opacity)
            .background {
                if pending {
                    GeometryReader { geo in
                        Color.clear.task {
                            let target = geo.frame(in: .global)
                            if motion != .fade {
                                if outgoing && !origin.isEmpty {
                                    x = origin.minX - target.minX - 12
                                    y = max(0, origin.minY - target.minY - 8)
                                } else {
                                    x = -10
                                    y = 16
                                }
                                if outgoing && motion == .spring { scaleProgress = 0 }
                            }
                            await Task.yield()
                            withAnimation(motion.horizontal) { x = 0 }
                            withAnimation(motion.vertical) { y = 0 }
                            withAnimation(.linear(duration: 0.5)) { scaleProgress = 1 }
                            withAnimation(.easeOut(duration: 0.16)) { opacity = 1 }
                            pending = false
                        }
                    }
                }
            }
    }
}

private struct SendPulse: AnimatableModifier {
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.scaleEffect(SendScale.value(at: progress), anchor: .bottomTrailing)
    }
}
