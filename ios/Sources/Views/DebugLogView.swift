import SwiftUI
import UIKit

struct DebugLogView: View {
    @ObservedObject var logger: DebugLogger
    @State private var selectedLevel: DebugLogLevel? = nil
    @State private var searchText: String = ""
    @State private var copiedBanner: Bool = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filteredEntries: [DebugLogEntry] {
        logger.entries.reversed().filter { entry in
            if let level = selectedLevel, entry.level != level {
                return false
            }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                return entry.message.lowercased().contains(q)
                    || entry.category.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                levelFilterBar
                Divider()
                if filteredEntries.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("暂无匹配的调试日志")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                } else {
                    List(filteredEntries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(entry.level.rawValue)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(levelColor(entry.level).opacity(0.16))
                                    .foregroundColor(levelColor(entry.level))
                                    .cornerRadius(4)
                                Text(entry.category)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("调试日志")
            .searchable(text: $searchText, prompt: "搜索 request_id、错误码或事件")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            UIPasteboard.general.string = logger.exportText()
                            copiedBanner = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedBanner = false
                            }
                        } label: {
                            Image(systemName: copiedBanner ? "checkmark" : "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            logger.clear()
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
        }
    }

    private var levelFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "全部 (\(logger.entries.count))", isSelected: selectedLevel == nil) {
                    selectedLevel = nil
                }
                ForEach(DebugLogLevel.allCases, id: \.self) { level in
                    filterChip(title: level.rawValue, isSelected: selectedLevel == level) {
                        selectedLevel = level
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                .foregroundColor(isSelected ? .white : .primary)
                .clipShape(Capsule())
        }
    }

    private func levelColor(_ level: DebugLogLevel) -> Color {
        switch level {
        case .info: return .blue
        case .net: return .teal
        case .event: return .green
        case .warn: return .orange
        case .error: return .red
        }
    }
}
