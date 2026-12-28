import Foundation

final class LocalPersistence {
    private let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(baseDirectory: URL? = nil) {
        if let dir = baseDirectory {
            self.baseDirectory = dir
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.baseDirectory = docs.appendingPathComponent("DotsBridgeClient", isDirectory: true)
        }
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601

        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        try? FileManager.default.createDirectory(at: self.baseDirectory, withIntermediateDirectories: true)
    }

    private var configURL: URL { baseDirectory.appendingPathComponent("config.json") }
    private var historyURL: URL { baseDirectory.appendingPathComponent("chat_history.json") }
    private var dedupURL: URL { baseDirectory.appendingPathComponent("seen_message_ids.json") }

    func loadConfig() -> BridgeConfig {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? decoder.decode(BridgeConfig.self, from: data) else {
            return BridgeConfig()
        }
        return config
    }

    func saveConfig(_ config: BridgeConfig) {
        guard let data = try? encoder.encode(config) else { return }
        try? data.write(to: configURL, options: .atomic)
    }

    func loadChatHistory() -> [ChatEntry] {
        guard let data = try? Data(contentsOf: historyURL),
              let entries = try? decoder.decode([ChatEntry].self, from: data) else {
            return []
        }
        return entries
    }

    func saveChatHistory(_ entries: [ChatEntry]) {
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: historyURL, options: .atomic)
    }

    func loadSeenMessageIDs() -> Set<String> {
        guard let data = try? Data(contentsOf: dedupURL),
              let list = try? decoder.decode([String].self, from: data) else {
            return []
        }
        return Set(list)
    }

    func saveSeenMessageIDs(_ ids: Set<String>) {
        // Keep bounded to the most recent 5000 unique IDs to prevent unbounded growth.
        let list = Array(ids.prefix(5000))
        guard let data = try? encoder.encode(list) else { return }
        try? data.write(to: dedupURL, options: .atomic)
    }

    func exportHistoryText(_ entries: [ChatEntry]) -> String {
        let formatter = ISO8601DateFormatter()
        return entries.map { entry in
            var parts = ["[\(formatter.string(from: entry.timestamp))] [\(entry.role.rawValue)]"]
            if let reqId = entry.requestId { parts.append("request_id=\(reqId)") }
            if let msgId = entry.bridgeMessageId { parts.append("msg_id=\(msgId)") }
            if let seq = entry.sequence { parts.append("seq=\(seq)") }
            if let d = entry.deliveryStatus { parts.append("delivery=\(d.rawValue)") }
            if let r = entry.replyStatus { parts.append("reply=\(r.rawValue)") }
            return "\(parts.joined(separator: " "))\n\(entry.text)"
        }.joined(separator: "\n\n---\n\n")
    }
}
