import Foundation

struct OpenAISSEEvent: Equatable {
    let kind: BridgeMessageKind
    let text: String
    let requestId: String?
    let messageId: String?
    let sequence: Int?
    let supersededBy: String?
}

struct OpenAIRESTResult: Equatable {
    let text: String
    let requestId: String?
    let cancelled: Bool
    let supersededBy: String?
}

enum OpenAIWSEvent {
    case subscribed(consumerId: String, channel: String, cursor: Int)
    case push(ReceivedBridgeMessage)
    case pushAcked(messageId: String, sequence: Int)
    case progress(streamId: String?, text: String, itemId: String)
    case finalReply(streamId: String?, text: String, requestId: String?)
    case cancelled(streamId: String?, requestId: String?, supersededBy: String?)
    case failed(streamId: String?, code: String, message: String, requestId: String?)
    case error(code: String, message: String, status: Int?, streamId: String?)
}

final class OpenAIConnectorClient {
    private let delegate = NoRedirectSessionDelegate()

    private func makeSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = max(timeout, 30)
        config.timeoutIntervalForResource = max(timeout + 30, 60)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func checkHealth(baseURL: String) async throws -> HealthResponse {
        let url = try buildHTTPURL(baseURL: baseURL, path: "/health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let session = makeSession(timeout: 15)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw BridgeClientError.httpError(statusCode: code, code: "health_failed", message: "连接器健康检查失败", requestId: nil)
        }
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    func listModels(baseURL: String, apiKey: String) async throws -> [String] {
        let url = try buildHTTPURL(baseURL: baseURL, path: "/v1/models")
        let req = try makeAuthRequest(url: url, method: "GET", apiKey: apiKey)
        let session = makeSession(timeout: 15)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw BridgeClientError.networkError("收到非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw BridgeHTTPClient.parseHTTPError(statusCode: http.statusCode, data: data, headers: http.allHeaderFields)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else {
            throw BridgeClientError.decodingError("无法解析 /v1/models 响应")
        }
        return list.compactMap { $0["id"] as? String }
    }

    func sendChatREST(
        baseURL: String,
        apiKey: String,
        text: String,
        timeout: TimeInterval,
        idempotencyKey: String? = nil
    ) async throws -> OpenAIRESTResult {
        let url = try buildHTTPURL(baseURL: baseURL, path: "/v1/chat/completions")
        let payload: [String: Any] = [
            "model": "dots",
            "messages": [["role": "user", "content": text]],
            "stream": false
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var req = try makeAuthRequest(url: url, method: "POST", apiKey: apiKey, body: body)
        if let idempotencyKey, !idempotencyKey.isEmpty {
            req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        let session = makeSession(timeout: timeout)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let error as URLError where error.code == .timedOut {
            throw BridgeClientError.timeout(requestId: nil)
        } catch {
            throw BridgeClientError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw BridgeClientError.networkError("收到非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw BridgeHTTPClient.parseHTTPError(statusCode: http.statusCode, data: data, headers: http.allHeaderFields)
        }
        let headerReqId = http.allHeaderFields.first {
            String(describing: $0.key).lowercased() == "x-dots-request-id"
        }?.value as? String

        return try Self.parseRESTResponse(data: data, headerRequestId: headerReqId)
    }

    func streamChatSSE(
        baseURL: String,
        apiKey: String,
        text: String,
        timeout: TimeInterval,
        idempotencyKey: String? = nil,
        onRequestId: @escaping (String) async -> Void,
        onEvent: @escaping (OpenAISSEEvent) async -> Void
    ) async throws {
        let url = try buildHTTPURL(baseURL: baseURL, path: "/v1/chat/completions")
        let payload: [String: Any] = [
            "model": "dots",
            "messages": [["role": "user", "content": text]],
            "stream": true
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var req = try makeAuthRequest(url: url, method: "POST", apiKey: apiKey, body: body)
        if let idempotencyKey, !idempotencyKey.isEmpty {
            req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        let session = makeSession(timeout: timeout)
        defer { session.invalidateAndCancel() }

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch let error as URLError where error.code == .timedOut {
            throw BridgeClientError.timeout(requestId: nil)
        } catch {
            throw BridgeClientError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw BridgeClientError.networkError("收到非 HTTP 响应")
        }

        var currentRequestId = http.allHeaderFields.first {
            String(describing: $0.key).lowercased() == "x-dots-request-id"
        }?.value as? String

        if let reqId = currentRequestId {
            await onRequestId(reqId)
        }

        guard (200...299).contains(http.statusCode) else {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
                if errorData.count > 65536 { break }
            }
            throw BridgeHTTPClient.parseHTTPError(statusCode: http.statusCode, data: errorData, headers: http.allHeaderFields)
        }

        for try await line in bytes.lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix(":") {
                continue
            }
            guard trimmed.hasPrefix("data:") else { continue }
            let dataPart = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if dataPart == "[DONE]" {
                break
            }
            if let parsed = try Self.parseSSEDataLine(dataPart, fallbackRequestId: currentRequestId) {
                if let reqId = parsed.requestId, currentRequestId == nil {
                    currentRequestId = reqId
                    await onRequestId(reqId)
                }
                await onEvent(parsed)
            }
        }
    }

    // MARK: - Static Parsers (Tested Directly by XCTest)

    static func parseRESTResponse(data: Data, headerRequestId: String?) throws -> OpenAIRESTResult {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeClientError.decodingError("REST 响应不是有效 JSON 对象")
        }
        let bridgeMeta = obj["dots_bridge"] as? [String: Any]
        let reqId = (bridgeMeta?["request_id"] as? String) ?? headerRequestId
        if let kind = bridgeMeta?["kind"] as? String, kind == "cancel" {
            return OpenAIRESTResult(
                text: "",
                requestId: reqId,
                cancelled: true,
                supersededBy: bridgeMeta?["superseded_by"] as? String
            )
        }
        guard let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw BridgeClientError.decodingError("REST 响应缺少 choices[0].message.content")
        }
        return OpenAIRESTResult(text: content, requestId: reqId, cancelled: false, supersededBy: nil)
    }

    static func parseSSEDataLine(_ jsonString: String, fallbackRequestId: String?) throws -> OpenAISSEEvent? {
        guard let data = jsonString.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeClientError.decodingError("无法解析 SSE JSON 帧")
        }
        if let errorObj = obj["error"] as? [String: Any] {
            let code = (errorObj["code"] as? String) ?? "sse_error"
            let message = (errorObj["message"] as? String) ?? "SSE 流返回错误"
            let reqId = (errorObj["request_id"] as? String) ?? fallbackRequestId
            if code == "bridge_reply_timeout" {
                throw BridgeClientError.timeout(requestId: reqId)
            }
            throw BridgeClientError.httpError(statusCode: 502, code: code, message: message, requestId: reqId)
        }
        guard let bridgeMeta = obj["dots_bridge"] as? [String: Any],
              let kindRaw = bridgeMeta["kind"] as? String,
              let kind = BridgeMessageKind(rawValue: kindRaw) else {
            // Opening role chunk or finish chunk without dots_bridge payload
            return nil
        }
        let reqId = (bridgeMeta["request_id"] as? String) ?? fallbackRequestId
        let msgId = bridgeMeta["message_id"] as? String
        let seq = bridgeMeta["sequence"] as? Int
        let supersededBy = bridgeMeta["superseded_by"] as? String
        var text = ""
        if let choices = obj["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any],
           let content = delta["content"] as? String {
            text = kind == .progress ? content.trimmingCharacters(in: .newlines) : content
        }
        return OpenAISSEEvent(
            kind: kind,
            text: text,
            requestId: reqId,
            messageId: msgId,
            sequence: seq,
            supersededBy: supersededBy
        )
    }

    // MARK: - URL Helpers

    func buildHTTPURL(baseURL: String, path: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleaned = trimmed.hasSuffix("/v1") ? String(trimmed.dropLast(3)) : trimmed
        guard let url = URL(string: cleaned + path),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw BridgeClientError.invalidConfiguration("连接器地址无效：\(baseURL)")
        }
        return url
    }

    func buildWebSocketURL(baseURL: String) throws -> URL {
        let httpURL = try buildHTTPURL(baseURL: baseURL, path: "/v1/responses")
        guard var components = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
            throw BridgeClientError.invalidConfiguration("无法构造 WebSocket 地址")
        }
        components.scheme = (httpURL.scheme?.lowercased() == "https") ? "wss" : "ws"
        guard let wsURL = components.url else {
            throw BridgeClientError.invalidConfiguration("WebSocket 地址无效")
        }
        return wsURL
    }

    private func makeAuthRequest(url: URL, method: String, apiKey: String, body: Data? = nil) throws -> URLRequest {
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
}

final class OpenAIWebSocketSession {
    private let connectorClient = OpenAIConnectorClient()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var itemPhases: [String: String] = [:]
    private var itemTexts: [String: String] = [:]

    var isConnected: Bool { task != nil }

    func connect(
        baseURL: String,
        apiKey: String,
        consumerId: String,
        onEvent: @escaping (OpenAIWSEvent) async -> Void,
        onDisconnect: @escaping (String?) async -> Void
    ) async throws {
        disconnect()
        let wsURL = try connectorClient.buildWebSocketURL(baseURL: baseURL)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw BridgeClientError.invalidConfiguration("请先在配置页填写 API Key")
        }
        var request = URLRequest(url: wsURL)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        let urlSession = URLSession(configuration: config)
        let wsTask = urlSession.webSocketTask(with: request)
        self.session = urlSession
        self.task = wsTask
        wsTask.resume()

        // Subscribe to proactive push messages using dots-bridge extension event.
        try await sendJSON(["type": "dots.subscribe", "consumer_id": consumerId])

        receiveLoopTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    let rawString: String
                    switch message {
                    case .string(let s):
                        rawString = s
                    case .data(let d):
                        rawString = String(data: d, encoding: .utf8) ?? ""
                    @unknown default:
                        continue
                    }
                    if let event = self.parseWSFrame(rawString) {
                        await onEvent(event)
                    }
                } catch {
                    if !Task.isCancelled {
                        await onDisconnect(error.localizedDescription)
                    }
                    break
                }
            }
        }
    }

    func sendResponseCreate(text: String, streamId: String) async throws {
        try await sendJSON([
            "type": "response.create",
            "model": "dots",
            "input": text,
            "stream_id": streamId
        ])
    }

    func sendPushAck(messageId: String) async throws {
        try await sendJSON([
            "type": "dots.push.ack",
            "message_id": messageId
        ])
    }

    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        itemPhases.removeAll()
        itemTexts.removeAll()
    }

    private func sendJSON(_ payload: [String: Any]) async throws {
        guard let task else {
            throw BridgeClientError.networkError("WebSocket 未连接")
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let text = String(data: data, encoding: .utf8) else {
            throw BridgeClientError.decodingError("无法编码 WebSocket JSON")
        }
        try await task.send(.string(text))
    }

    func parseWSFrame(_ raw: String) -> OpenAIWSEvent? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        let streamId = obj["stream_id"] as? String

        switch type {
        case "dots.subscribed":
            let consumer = (obj["consumer_id"] as? String) ?? ""
            let channel = (obj["channel"] as? String) ?? "default"
            let cursor = (obj["cursor"] as? Int) ?? 0
            return .subscribed(consumerId: consumer, channel: channel, cursor: cursor)

        case "dots.push":
            if let msgObj = obj["message"],
               let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
               let received = try? JSONDecoder().decode(ReceivedBridgeMessage.self, from: msgData) {
                return .push(received)
            }
            return nil

        case "dots.push.acked":
            let msgId = (obj["message_id"] as? String) ?? ""
            let seq = (obj["sequence"] as? Int) ?? 0
            return .pushAcked(messageId: msgId, sequence: seq)

        case "response.output_item.added":
            if let item = obj["item"] as? [String: Any], let itemId = item["id"] as? String {
                itemPhases[itemId] = (item["phase"] as? String) ?? "final_answer"
                itemTexts[itemId] = ""
            }
            return nil

        case "response.output_text.delta":
            if let itemId = obj["item_id"] as? String, let delta = obj["delta"] as? String {
                itemTexts[itemId, default: ""] += delta
            }
            return nil

        case "response.output_item.done":
            if let item = obj["item"] as? [String: Any], let itemId = item["id"] as? String {
                let phase = (item["phase"] as? String) ?? itemPhases[itemId] ?? "final_answer"
                let text = itemTexts[itemId] ?? ""
                itemPhases.removeValue(forKey: itemId)
                itemTexts.removeValue(forKey: itemId)
                if phase == "commentary" && !text.isEmpty {
                    return .progress(streamId: streamId, text: text, itemId: itemId)
                }
            }
            return nil

        case "response.completed":
            let resp = obj["response"] as? [String: Any] ?? [:]
            let metadata = resp["metadata"] as? [String: Any] ?? [:]
            let reqId = metadata["dots_bridge_request_id"] as? String
            let status = resp["status"] as? String
            let kind = metadata["dots_bridge_kind"] as? String
            if status == "cancelled" || kind == "cancel" {
                return .cancelled(
                    streamId: streamId,
                    requestId: reqId,
                    supersededBy: metadata["dots_bridge_superseded_by"] as? String
                )
            }
            // Extract final_answer text from response.output
            var finalText = ""
            if let outputs = resp["output"] as? [[String: Any]] {
                for item in outputs {
                    let phase = item["phase"] as? String
                    if phase == nil || phase == "final_answer" {
                        if let parts = item["content"] as? [[String: Any]] {
                            let joined = parts.compactMap { $0["text"] as? String }.joined()
                            if !joined.isEmpty {
                                finalText = joined
                            }
                        }
                    }
                }
            }
            return .finalReply(streamId: streamId, text: finalText, requestId: reqId)

        case "response.failed", "response.incomplete":
            let resp = obj["response"] as? [String: Any] ?? [:]
            let metadata = resp["metadata"] as? [String: Any] ?? [:]
            let err = resp["error"] as? [String: Any] ?? [:]
            let code = (metadata["dots_bridge_error_code"] as? String)
                ?? (err["code"] as? String)
                ?? type
            let message = (err["message"] as? String) ?? "WebSocket 响应失败 (\(type))"
            let reqId = metadata["dots_bridge_request_id"] as? String
            return .failed(streamId: streamId, code: code, message: message, requestId: reqId)

        case "error":
            let err = obj["error"] as? [String: Any] ?? [:]
            let code = (err["code"] as? String) ?? "ws_error"
            let message = (err["message"] as? String) ?? "WebSocket 错误"
            let status = obj["status"] as? Int
            return .error(code: code, message: message, status: status, streamId: streamId)

        default:
            return nil
        }
    }
}
