import Foundation

@MainActor
final class DebugLogger: ObservableObject {
    @Published private(set) var entries: [DebugLogEntry] = []

    private let maxEntries = 1000
    private var secretsToRedact: [String] = []

    func updateSecrets(_ secrets: [String]) {
        secretsToRedact = secrets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 6 }
    }

    func log(_ level: DebugLogLevel, category: String, _ message: String) {
        let safe = Self.redact(message, secrets: secretsToRedact)
        let entry = DebugLogEntry(level: level, category: category, message: safe)
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportText() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return entries.map { e in
            "[\(formatter.string(from: e.timestamp))] [\(e.level.rawValue)] [\(e.category)] \(e.message)"
        }.joined(separator: "\n")
    }

    nonisolated static func redact(_ raw: String, secrets: [String]) -> String {
        var output = raw
        for secret in secrets where secret.count >= 6 {
            output = output.replacingOccurrences(of: secret, with: "***REDACTED***")
        }
        // Also redact Bearer tokens if any accidentally appear
        if let regex = try? NSRegularExpression(pattern: "Bearer\\s+[A-Za-z0-9._~+/=-]{8,}", options: [.caseInsensitive]) {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "Bearer ***REDACTED***")
        }
        return output
    }
}
