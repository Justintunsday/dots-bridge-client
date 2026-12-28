import Foundation

final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Mirror dots-bridge's follow_redirects=False security posture.
        completionHandler(nil)
    }
}

final class BridgeHTTPClient {
    private let session: URLSession
    private let delegate = NoRedirectSessionDelegate()
    private let decoder = JSONDecoder()

    init(timeout: TimeInterval = 15) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 60)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func checkHealth(baseURL: String) async throws -> HealthResponse {
        let url = try buildURL(baseURL: baseURL, path: "/health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, _) = try await perform(req)
        return try decode(HealthResponse.self, from: data)
    }

    func listSubscriptions(baseURL: String, apiKey: String) async throws -> [SubscriptionInfo] {
        let url = try buildURL(baseURL: baseURL, path: "/api/subscriptions")
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(SubscriptionsResponse.self, from: data).subscriptions
    }

    func deleteSubscription(baseURL: String, apiKey: String, subscriptionId: String) async throws {
        let encoded = try encodePathSegment(subscriptionId, name: "subscription_id")
        let url = try buildURL(baseURL: baseURL, path: "/api/subscriptions/\(encoded)")
        let req = try authorizedRequest(url: url, method: "DELETE", apiKey: apiKey)
        _ = try await perform(req)
    }

    func sendMessage(
        baseURL: String,
        apiKey: String,
        text: String,
        channel: String,
        subscriptionId: String? = nil,
        metadata: [String: String] = ["source": "dots-bridge-ios"],
        idempotencyKey: String? = nil
    ) async throws -> BridgeMessageStatus {
        let url = try buildURL(baseURL: baseURL, path: "/api/messages")
        var body: [String: Any] = [
            "text": text,
            "channel": channel,
            "metadata": metadata
        ]
        if let sub = subscriptionId, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["subscription_id"] = sub.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let key = idempotencyKey, !key.isEmpty {
            body["idempotency_key"] = key
        }
        let payload = try JSONSerialization.data(withJSONObject: body)
        let req = try authorizedRequest(url: url, method: "POST", apiKey: apiKey, body: payload)
        let (data, _) = try await perform(req)
        return try decode(BridgeMessageStatus.self, from: data)
    }

    func getMessage(baseURL: String, apiKey: String, requestId: String) async throws -> BridgeMessageStatus {
        let encoded = try encodePathSegment(requestId, name: "request_id")
        let url = try buildURL(baseURL: baseURL, path: "/api/messages/\(encoded)")
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(BridgeMessageStatus.self, from: data)
    }

    func listResponseMessages(
        baseURL: String,
        apiKey: String,
        requestId: String,
        after: Int = 0,
        limit: Int = 100
    ) async throws -> [ReceivedBridgeMessage] {
        let encoded = try encodePathSegment(requestId, name: "request_id")
        let query = [
            URLQueryItem(name: "after", value: String(after)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        let url = try buildURL(baseURL: baseURL, path: "/api/messages/\(encoded)/responses", queryItems: query)
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(ReceivedMessagesResponse.self, from: data).messages.sorted { $0.sequence < $1.sequence }
    }

    func listReceived(
        baseURL: String,
        apiKey: String,
        after: Int = 0,
        limit: Int = 100,
        channel: String? = nil
    ) async throws -> [ReceivedBridgeMessage] {
        var query = [
            URLQueryItem(name: "after", value: String(after)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let channel, !channel.isEmpty {
            query.append(URLQueryItem(name: "channel", value: channel))
        }
        let url = try buildURL(baseURL: baseURL, path: "/api/received", queryItems: query)
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(ReceivedMessagesResponse.self, from: data).messages.sorted { $0.sequence < $1.sequence }
    }

    func getConsumerCursor(
        baseURL: String,
        apiKey: String,
        consumerId: String,
        channel: String? = nil
    ) async throws -> Int {
        let encoded = try encodePathSegment(consumerId, name: "consumer_id")
        var query: [URLQueryItem] = []
        if let channel, !channel.isEmpty {
            query.append(URLQueryItem(name: "channel", value: channel))
        }
        let url = try buildURL(baseURL: baseURL, path: "/api/consumers/\(encoded)", queryItems: query)
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(ConsumerCursorResponse.self, from: data).cursor
    }

    func acknowledgeReceived(
        baseURL: String,
        apiKey: String,
        consumerId: String,
        sequence: Int,
        channel: String? = nil
    ) async throws -> Int {
        let encoded = try encodePathSegment(consumerId, name: "consumer_id")
        let url = try buildURL(baseURL: baseURL, path: "/api/consumers/\(encoded)/ack")
        var body: [String: Any] = ["sequence": sequence]
        if let channel, !channel.isEmpty {
            body["channel"] = channel
        } else {
            body["channel"] = NSNull()
        }
        let payload = try JSONSerialization.data(withJSONObject: body)
        let req = try authorizedRequest(url: url, method: "POST", apiKey: apiKey, body: payload)
        let (data, _) = try await perform(req)
        return try decode(ConsumerCursorResponse.self, from: data).cursor
    }

    // MARK: - Optional Companion Bridge Control API

    func getCompanionStatus(baseURL: String, apiKey: String) async throws -> CompanionStatus {
        let url = try buildURL(baseURL: baseURL, path: "/control/status")
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(CompanionStatus.self, from: data)
    }

    func sendCompanionAction(baseURL: String, apiKey: String, path: String) async throws -> CompanionStatus {
        let url = try buildURL(baseURL: baseURL, path: path)
        let req = try authorizedRequest(url: url, method: "POST", apiKey: apiKey, body: Data("{}".utf8))
        let (data, _) = try await perform(req)
        return try decode(CompanionStatus.self, from: data)
    }

    // MARK: - Helpers

    private func buildURL(baseURL: String, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed + path) else {
            throw BridgeClientError.invalidConfiguration("无效的服务地址：\(baseURL)")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw BridgeClientError.invalidConfiguration("服务地址必须以 http:// 或 https:// 开头")
        }
        return url
    }

    private func encodePathSegment(_ value: String, name: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else {
            throw BridgeClientError.invalidConfiguration("\(name) 不能为空")
        }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) else {
            throw BridgeClientError.invalidConfiguration("无法编码 \(name)")
        }
        return encoded
    }

    private func authorizedRequest(url: URL, method: String, apiKey: String, body: Data? = nil) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw BridgeClientError.invalidConfiguration("请先在配置页填写 API Key")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw BridgeClientError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw BridgeClientError.networkError("收到非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw Self.parseHTTPError(statusCode: http.statusCode, data: data, headers: http.allHeaderFields)
        }
        return (data, http)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw BridgeClientError.decodingError(error.localizedDescription)
        }
    }

    static func parseHTTPError(statusCode: Int, data: Data, headers: [AnyHashable: Any]) -> BridgeClientError {
        let headerRequestId = headers.first { String(describing: $0.key).lowercased() == "x-dots-request-id" }?.value as? String
        if let payload = try? JSONDecoder().decode(BridgeErrorPayload.self, from: data) {
            let code = payload.error?.code ?? payload.code ?? "http_\(statusCode)"
            let message = payload.error?.message ?? payload.message ?? "请求失败 (HTTP \(statusCode))"
            let reqId = payload.error?.requestId ?? headerRequestId
            return .httpError(statusCode: statusCode, code: code, message: message, requestId: reqId)
        }
        return .httpError(statusCode: statusCode, code: "http_\(statusCode)", message: "请求失败 (HTTP \(statusCode))", requestId: headerRequestId)
    }
}
