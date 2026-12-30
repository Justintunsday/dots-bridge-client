import SwiftUI
import UIKit

struct DebugLogView: View {
    @ObservedObject var logger: DebugLogger
    @State private var selectedLevel: DebugLogLevel?
    @State private var searchText = ""
    @State private var copied = false
    @State private var clearing = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("bridge.palette") private var palette = BridgePalette.lagoon
    @Namespace private var selection

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filteredEntries: [DebugLogEntry] {
        logger.entries.reversed().filter { entry in
            (selectedLevel == nil || entry.level == selectedLevel)
                && (searchText.isEmpty || entry.message.localizedCaseInsensitiveContains(searchText)
                    || entry.category.localizedCaseInsensitiveContains(searchText))
        }
    }

    var body: some View {
        let entries = filteredEntries
        NavigationStack {
            VStack(spacing: 0) {
                levelFilterBar
                if entries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 38, weight: .light)).foregroundStyle(palette.tint)
                        Text(logger.entries.isEmpty ? "暂无调试日志" : "没有符合条件的日志")
                            .font(.headline)
                        if !logger.entries.isEmpty {
                            Button("清除筛选") { selectedLevel = nil; searchText = "" }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(entries) { entry in
                                row(entry)
                            }
                        } header: {
                            Text("\(entries.count) 条记录 · 最新在前")
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("调试日志")
            .searchable(text: $searchText, prompt: "请求 ID、错误码或事件")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { copy(logger.exportText()) } label: {
                            Label("复制全部日志", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) { clearing = true } label: {
                            Label("清空全部日志", systemImage: "trash")
                        }
                    } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("日志操作") }
                    .disabled(logger.entries.isEmpty)
                }
            }
            .alert("清空全部调试日志？", isPresented: $clearing) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) { logger.clear() }
            } message: {
                Text("这会清除所有日志，包括当前筛选隐藏的记录。")
            }
            .overlay(alignment: .top) {
                if copied { BridgeToast(text: "已复制到剪贴板") }
            }
            .animation(.easeOut(duration: 0.18), value: copied)
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                copied = false
            }
        }
    }

    private func row(_ entry: DebugLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(color(entry.level)).frame(width: 8, height: 8)
                Text(entry.level.rawValue).font(.caption.bold())
                Text(entry.category).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text(Self.timeFormatter.string(from: entry.timestamp))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(entry.message).font(.footnote.monospaced()).textSelection(.enabled)
        }
        .padding(.vertical, 5)
        .swipeActions {
            Button { copy(entry.message) } label: { Label("复制", systemImage: "doc.on.doc") }
                .tint(palette.tint)
        }
    }

    private var levelFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                chip(nil)
                ForEach(DebugLogLevel.allCases, id: \.self) { level in chip(level) }
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
        }
    }

    private func chip(_ level: DebugLogLevel?) -> some View {
        let active = level == selectedLevel
        return Button {
            withAnimation(reduced ? nil : .spring(response: 0.33, dampingFraction: 0.82)) {
                selectedLevel = level
            }
        } label: {
            Text(level?.rawValue ?? "全部")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(active ? Color.white : Color.secondary)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background {
                    if active {
                        Capsule().fill(palette.ink).matchedGeometryEffect(id: "filter", in: selection)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        copied = true
    }

    private func color(_ level: DebugLogLevel) -> Color {
        switch level {
        case .info: return .blue
        case .net: return .teal
        case .event: return .green
        case .warn: return .orange
        case .error: return .red
        }
    }
}
