import Foundation

enum TransportMode: String, CaseIterable, Codable, Identifiable {
    case nativeBridge = "native_bridge"
    case openaiWebSocket = "openai_ws"
    case openaiSSE = "openai_sse"
    case openaiREST = "openai_rest"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .nativeBridge: return "原生 Bridge API"
        case .openaiWebSocket: return "OpenAI WebSocket"
        case .openaiSSE: return "OpenAI SSE 流式"
        case .openaiREST: return "OpenAI REST"
        }
    }

    var shortName: String {
        switch self {
        case .nativeBridge: return "原生 API"
        case .openaiWebSocket: return "WS"
        case .openaiSSE: return "SSE"
        case .openaiREST: return "REST"
        }
    }

    var descriptionText: String {
        switch self {
        case .nativeBridge:
            return "直连 dots-bridge HTTP API，支持异步进度、最终回复、主动推送与 consumer_id 断点续传（推荐）。"
        case .openaiWebSocket:
            return "通过 OpenAI 兼容连接器 WS /v1/responses 通信，支持进度、回复及 dots.subscribe 主动推送。"
        case .openaiSSE:
            return "通过 POST /v1/chat/completions (stream=true) 接收进度更新与最终回复。"
        case .openaiREST:
            return "通过 POST /v1/chat/completions (stream=false) 等待并接收最终回复。"
        }
    }
}

enum BridgeMessageKind: String, Codable, Equatable {
    case progress
    case reply
    case push
    case cancel

    var label: String {
        switch self {
        case .progress: return "任务进度"
        case .reply: return "Dot 回复"
        case .push: return "主动推送"
        case .cancel: return "请求已取消"
        }
    }
}

enum DeliveryStatus: String, Codable, Equatable {
    case queued
    case delivering
    case accepted
    case failed
    case cancelled
    case unknown

    init(rawOrUnknown: String?) {
        guard let raw = rawOrUnknown, let parsed = DeliveryStatus(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }

    var displayName: String {
        switch self {
        case .queued: return "已入队 (queued)"
        case .delivering: return "投递中 (delivering)"
        case .accepted: return "Webhook已接收 (accepted)"
        case .failed: return "投递失败 (failed)"
        case .cancelled: return "投递取消 (cancelled)"
        case .unknown: return "未知"
        }
    }
}

enum ReplyStatus: String, Codable, Equatable {
    case pending
    case replied
    case expired
    case cancelled
    case timedOutClient = "client_timeout"
    case unknown

    init(rawOrUnknown: String?) {
        guard let raw = rawOrUnknown, let parsed = ReplyStatus(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }

    var displayName: String {
        switch self {
        case .pending: return "等待 Dot 回复 (pending)"
        case .replied: return "Dot 已回复 (replied)"
        case .expired: return "回复窗口过期 (expired)"
        case .cancelled: return "已取消 (cancelled)"
        case .timedOutClient: return "客户端等待超时（请求仍有效）"
        case .unknown: return "未知"
        }
    }
}

struct SubscriptionInfo: Codable, Identifiable, Equatable {
    let id: String
    let channel: String
    let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case channel
        case expiresAt = "expires_at"
    }

    var expirationDate: Date? {
        ISO8601DateParser.parse(expiresAt)
    }

    var isExpired: Bool {
        guard let date = expirationDate else { return false }
        return date <= Date()
    }
}

struct SubscriptionsResponse: Codable {
    let subscriptions: [SubscriptionInfo]
}

struct HealthResponse: Codable {
    let status: String
    let service: String?
}

struct ConsumerCursorResponse: Codable {
    let cursor: Int
}

struct BridgeMessageStatus: Codable, Equatable {
    let requestId: String
    let eventId: String?
    let subscriptionId: String?
    let channel: String?
    let text: String?
    let createdAt: String?
    let expiresAt: String?
    let deliveryStatus: String
    let attempts: Int?
    let statusCode: Int?
    let error: String?
    let replyStatus: String
    let reply: String?
    let repliedAt: String?
    let supersededBy: String?
    let cancelledAt: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case eventId = "event_id"
        case subscriptionId = "subscription_id"
        case channel
        case text
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case deliveryStatus = "delivery_status"
        case attempts
        case statusCode = "status_code"
        case error
        case replyStatus = "reply_status"
        case reply
        case repliedAt = "replied_at"
        case supersededBy = "superseded_by"
        case cancelledAt = "cancelled_at"
    }
}

struct ReceivedBridgeMessage: Codable, Identifiable, Equatable {
    let sequence: Int
    let id: String
    let kind: BridgeMessageKind
    let requestId: String?
    let channel: String
    let text: String
    let receivedAt: String
    let supersededBy: String?

    enum CodingKeys: String, CodingKey {
        case sequence
        case id
        case kind
        case requestId = "request_id"
        case channel
        case text
        case receivedAt = "received_at"
        case supersededBy = "superseded_by"
    }
}

struct ReceivedMessagesResponse: Codable {
    let messages: [ReceivedBridgeMessage]
}

struct BridgeErrorPayload: Codable {
    let code: String?
    let message: String?
    let error: InnerError?

    struct InnerError: Codable {
        let code: String?
        let message: String?
        let requestId: String?

        enum CodingKeys: String, CodingKey {
            case code
            case message
            case requestId = "request_id"
        }
    }
}

enum BridgeClientError: LocalizedError, Equatable {
    case invalidConfiguration(String)
    case httpError(statusCode: Int, code: String, message: String, requestId: String?)
    case networkError(String)
    case decodingError(String)
    case timeout(requestId: String?)
    case cancelled(requestId: String, supersededBy: String?)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            return "配置无效：\(msg)"
        case .httpError(let status, let code, let message, _):
            return "HTTP \(status) [\(code)]: \(message)"
        case .networkError(let msg):
            return "网络错误：\(msg)"
        case .decodingError(let msg):
            return "响应解析失败：\(msg)"
        case .timeout(let requestId):
            if let req = requestId {
                return "等待回复超时（请求未取消，可凭 \(req) 继续查询）"
            }
            return "请求等待超时"
        case .cancelled(let reqId, let by):
            if let by {
                return "请求 \(reqId) 已被新请求 \(by) 取代"
            }
            return "请求 \(reqId) 已取消"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .networkError:
            return true
        case .httpError(let status, let code, _, _):
            if code == "invalid_response" { return false }
            return status == 408 || status == 425 || status == 429 || status >= 500
        default:
            return false
        }
    }
}

enum ChatEntryRole: String, Codable, Equatable {
    case user
    case progress
    case reply
    case push
    case cancel
    case system
}

struct ChatEntry: Codable, Identifiable, Equatable {
    let id: String
    let role: ChatEntryRole
    var text: String
    let timestamp: Date
    var requestId: String?
    var eventId: String?
    var bridgeMessageId: String?
    var sequence: Int?
    var supersededBy: String?
    var deliveryStatus: DeliveryStatus?
    var replyStatus: ReplyStatus?
    var deliveryError: String?
    var transportMode: TransportMode?
    var acked: Bool?
}

struct BridgeConfig: Codable, Equatable {
    var bridgeBaseURL: String = "http://127.0.0.1:8765"
    var connectorBaseURL: String = "http://127.0.0.1:8766"
    var companionBaseURL: String = ""
    var publicHTTPSURL: String = ""
    var channel: String = "default"
    var consumerId: String = "dots-ios-client"
    var subscriptionId: String = ""
    var transportMode: TransportMode = .nativeBridge
    var replyTimeoutSeconds: Double = 600
    var pollIntervalSeconds: Double = 1.0
    var autoReconnect: Bool = true
}

enum DebugLogLevel: String, Codable, CaseIterable {
    case info = "INFO"
    case net = "NET"
    case event = "EVENT"
    case warn = "WARN"
    case error = "ERROR"
}

struct DebugLogEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let timestamp: Date
    let level: DebugLogLevel
    let category: String
    let message: String

    init(id: UUID = UUID(), timestamp: Date = Date(), level: DebugLogLevel, category: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

struct CompanionStatus: Codable, Equatable {
    let bridgeRunning: Bool
    let bridgeURL: String?
    let connectorRunning: Bool
    let connectorURL: String?
    let tunnelRunning: Bool
    let tunnelProvider: String?
    let publicBaseURL: String?
    let redirectURI: String?
    let clientId: String?
    let configPath: String?

    enum CodingKeys: String, CodingKey {
        case bridgeRunning = "bridge_running"
        case bridgeURL = "bridge_url"
        case connectorRunning = "connector_running"
        case connectorURL = "connector_url"
        case tunnelRunning = "tunnel_running"
        case tunnelProvider = "tunnel_provider"
        case publicBaseURL = "public_base_url"
        case redirectURI = "redirect_uri"
        case clientId = "client_id"
        case configPath = "config_path"
    }
}

enum ISO8601DateParser {
    private static let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let standard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ string: String) -> Date? {
        withFractional.date(from: string) ?? standard.date(from: string)
    }
}
