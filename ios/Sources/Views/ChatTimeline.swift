import SwiftUI

private struct HistoryBottom: PreferenceKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

struct ChatTimeline: View {
    @ObservedObject var viewModel: DotsBridgeViewModel
    @Binding var destination: String?
    let sendOrigin: CGRect
    let details: (String) -> Void
    let copy: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("bridge.motion") private var motion = SendMotion.spring
    @State private var position = TimelinePosition()
    @State private var count: Int?
    @State private var highlighted: String?
    @State private var arrivals = Set<String>()
    @Namespace private var bottom
    @Namespace private var viewport

    private var animation: SendMotion { reduced ? .fade : motion }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(HistoryRows(entries: viewModel.messages)) { item in
                            row(item).id(item.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    Color.clear.frame(height: 10)
                        .background {
                            GeometryReader { marker in
                                Color.clear.preference(key: HistoryBottom.self,
                                    value: marker.frame(in: .named(viewport)).maxY)
                            }
                        }
                        .id(bottom)
                }
                .coordinateSpace(name: viewport)
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(HistoryBottom.self) { y in
                    if let y, count == viewModel.messages.count {
                        position.update(distance: y - geometry.size.height)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !position.following {
                        Button { scrollToBottom(proxy) } label: {
                            Image(systemName: "chevron.down").font(.headline)
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: Circle())
                                .overlay(alignment: .top) {
                                    if position.unread > 0 {
                                        Text("\(position.unread)").font(.caption2.bold())
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .foregroundStyle(.white).background(Color.blue, in: Capsule())
                                            .offset(y: -10)
                                    }
                                }
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                        }
                        .buttonStyle(BridgePress())
                        .accessibilityLabel("回到最新消息，\(position.unread) 条未读")
                        .padding()
                        .transition(reduced ? .opacity : .scale.combined(with: .opacity))
                    }
                }
                .animation(reduced ? nil : .easeOut(duration: 0.2), value: position.following)
                .onAppear {
                    if count == nil || position.following {
                        proxy.scrollTo(bottom, anchor: .bottom)
                    }
                    count = viewModel.messages.count
                }
                .onChange(of: geometry.size.height) { _ in
                    if position.following { proxy.scrollTo(bottom, anchor: .bottom) }
                }
                .onChange(of: viewModel.messages.count) { newCount in
                    defer { count = newCount }
                    guard let count, newCount > count else {
                        if newCount == 0 { position = TimelinePosition() }
                        return
                    }
                    let sent = viewModel.messages.suffix(newCount - count).contains { $0.role == .user }
                    if position.appended(newCount - count, sent: sent) {
                        arrivals = Set(viewModel.messages.suffix(min(12, newCount - count)).map(\.id))
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: destination) { id in
                    guard let id else { return }
                    proxy.scrollTo(id, anchor: .center)
                    highlighted = id
                    destination = nil
                }
                .task(id: arrivals) {
                    guard !arrivals.isEmpty else { return }
                    do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
                    arrivals.removeAll()
                }
                .task(id: highlighted) {
                    guard highlighted != nil else { return }
                    do { try await Task.sleep(nanoseconds: 1_600_000_000) } catch { return }
                    withAnimation(.easeOut) { highlighted = nil }
                }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        position = TimelinePosition()
        withAnimation(animation == .fade ? nil : animation.vertical) {
            proxy.scrollTo(bottom, anchor: .bottom)
        }
    }

    private func row(_ item: HistoryRows.Element) -> some View {
        let entry = item.entry
        let previous = item.previous
        let next = item.next
        let inserted = count.map { item.index >= $0 } == true && (position.following || entry.role == .user)
        let arriving = inserted || arrivals.contains(entry.id)
        let sameDay = previous.map { Calendar.current.isDate($0.timestamp, inSameDayAs: entry.timestamp) } ?? false
        return VStack(spacing: 0) {
            if !sameDay {
                Text(entry.timestamp.formatted(.dateTime.year().month().day()))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.vertical, 8)
            }
            MessageBubble(entry: entry, tail: !entry.groups(with: next),
                          highlighted: highlighted == entry.id,
                          arriving: arriving, motion: animation, origin: sendOrigin,
                          details: { details(entry.id) },
                          refresh: { id in Task { await viewModel.resumeCheckRequest(requestId: id) } },
                          copy: copy)
                .padding(.top, previous?.groups(with: entry) == true ? 0 : 5)
        }
    }
}

// A snapshot keeps lazy rows and their neighbours consistent during insertion or clearing.
// Indexing is constant time and typing doesn't allocate an enumerated copy of the history.
private struct HistoryRows: RandomAccessCollection {
    struct Element: Identifiable {
        let index: Int
        let entry: ChatEntry
        let previous: ChatEntry?
        let next: ChatEntry?
        var id: String { entry.id }
    }

    let entries: [ChatEntry]
    var startIndex: Int { entries.startIndex }
    var endIndex: Int { entries.endIndex }
    subscript(i: Int) -> Element {
        Element(index: i, entry: entries[i],
                previous: i > startIndex ? entries[i - 1] : nil,
                next: i + 1 < endIndex ? entries[i + 1] : nil)
    }
}
