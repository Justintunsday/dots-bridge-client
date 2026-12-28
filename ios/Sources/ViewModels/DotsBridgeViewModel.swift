import Foundation

enum ReceiverConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int, reason: String)
    case error(String)

    var displayText: String {
        switch self {
        case .disconnected: return "未连接接收器"
        case .connecting: return "连接中..."
        case .connected: return "实时接收已连接"
        case .reconnecting(let attempt, _): return "断线重连中（第 \(attempt) 次）"
        case .error(let msg): return "接收异常：\(msg)"
        }
    }

    var isHealthy: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
final class DotsBridgeViewModel: ObservableObject {
    @Published var config: BridgeConfig
    @Published var apiKey: String
    @Published var messages: [ChatEntry] = []
    @Published var inputText: String = ""

    @Published var bridgeHealthy: Bool? = nil
    @Published var connectorHealthy: Bool? = nil
    @Published var subscriptions: [SubscriptionInfo] = []
    @Published var companionStatus: CompanionStatus? = nil

    @Published var receiverState: ReceiverConnectionState = .disconnected
    @Published var currentCursor: Int = 0
    @Published var isSending: Bool = false
    @Published var isRefreshingStatus: Bool = false
    @Published var lastStatusBanner: String? = nil

    let logger = DebugLogger()

    private let httpClient = BridgeHTTPClient()
    private let openaiClient = OpenAIConnectorClient()
    private let wsSession = OpenAIWebSocketSession()
    private let persistence: LocalPersistence

    private var seenMessageIDs: Set<String> = []
    private var receiverTask: Task<Void, Never>?
    private var requestMonitorTask: Task<Void, Never>?
    private var wsReconnectTask: Task<Void, Never>?
    private var wsTurnCounter: Int = 0
    private var wsStreamToEntryId: [String: String] = [:]
    private var wsReconnectAttempts: Int = 0

    init(persistence: LocalPersistence = LocalPersistence()) {
        self.persistence = persistence
        self.config = persistence.loadConfig()
        self.apiKey = KeychainStore.shared.loadAPIKey()
        self.messages = persistence.loadChatHistory()
        self.seenMessageIDs = persistence.loadSeenMessageIDs()
        self.logger.updateSecrets([self.apiKey])
        self.logger.log(.info, category: "APP", "Dots Bridge 客户端已启动，历史记录 \(messages.count) 条，已去重 ID \(seenMessageIDs.count) 个。")
    }

    // MARK: - Configuration

    func saveSettings(newConfig: BridgeConfig, newAPIKey: String) {
        let trimmedKey = newAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let transportChanged = newConfig.transportMode != config.transportMode
            || newConfig.bridgeBaseURL != config.bridgeBaseURL
            || newConfig.connectorBaseURL != config.connectorBaseURL
            || newConfig.consumerId != config.consumerId
            || newConfig.channel != config.channel
            || trimmedKey != apiKey

        self.config = newConfig
        self.apiKey = trimmedKey
        _ = KeychainStore.shared.saveAPIKey(trimmedKey)
        persistence.saveConfig(newConfig)
        logger.updateSecrets([trimmedKey])
        logger.log(.info, category: "CONFIG", "配置已保存：mode=\(newConfig.transportMode.rawValue), channel=\(newConfig.channel), consumer_id=\(newConfig.consumerId)")

        if transportChanged && receiverState != .disconnected {
            restartReceiver()
        }
    }

    func switchTransportMode(_ mode: TransportMode) {
        guard config.transportMode != mode else { return }
        config.transportMode = mode
        persistence.saveConfig(config)
        logger.log(.info, category: "CONFIG", "切换通信模式 -> \(mode.displayName)")
        if receiverState != .disconnected {
            restartReceiver()
        }
    }

    // MARK: - Status & Subscriptions

    func refreshStatus() async {
        isRefreshingStatus = true
        defer { isRefreshingStatus = false }

        // 1. Bridge /health
        do {
            let health = try await httpClient.checkHealth(baseURL: config.bridgeBaseURL)
            bridgeHealthy = (health.status == "ok")
            logger.log(.net, category: "HEALTH", "Bridge /health -> \(health.status)")
        } catch {
            bridgeHealthy = false
            logger.log(.warn, category: "HEALTH", "Bridge /health 失败：\(error.localizedDescription)")
        }

        // 2. Connector /health (optional)
        if !config.connectorBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                let health = try await openaiClient.checkHealth(baseURL: config.connectorBaseURL)
                connectorHealthy = (health.status == "ok")
                logger.log(.net, category: "HEALTH", "Connector /health -> \(health.status) (\(health.service ?? "-"))")
            } catch {
                connectorHealthy = false
                logger.log(.warn, category: "HEALTH", "Connector /health 不可达：\(error.localizedDescription)")
            }
        } else {
            connectorHealthy = nil
        }

        // 3. Subscriptions (requires apiKey)
        if !apiKey.isEmpty {
            do {
                let subs = try await httpClient.listSubscriptions(baseURL: config.bridgeBaseURL, apiKey: apiKey)
                subscriptions = subs
                logger.log(.net, category: "SUBS", "活跃订阅数：\(subs.count)")
            } catch {
                logger.log(.error, category: "SUBS", "查询订阅失败：\(error.localizedDescription)")
                lastStatusBanner = "订阅查询失败：\(error.localizedDescription)"
            }
        }

        // 4. Optional Companion Control status
        if !config.companionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !apiKey.isEmpty {
            do {
                let status = try await httpClient.getCompanionStatus(baseURL: config.companionBaseURL, apiKey: apiKey)
                companionStatus = status
                if config.publicHTTPSURL.isEmpty, let pub = status.publicBaseURL, !pub.isEmpty {
                    config.publicHTTPSURL = pub
                    persistence.saveConfig(config)
                }
                logger.log(.net, category: "COMPANION", "伴侣服务状态：bridge=\(status.bridgeRunning), connector=\(status.connectorRunning), tunnel=\(status.tunnelRunning)")
            } catch {
                companionStatus = nil
                logger.log(.warn, category: "COMPANION", "伴侣控制端未连接：\(error.localizedDescription)")
            }
        } else {
            companionStatus = nil
        }
    }

    func deleteSubscription(_ sub: SubscriptionInfo) async {
        do {
            try await httpClient.deleteSubscription(baseURL: config.bridgeBaseURL, apiKey: apiKey, subscriptionId: sub.id)
            logger.log(.warn, category: "SUBS", "已删除订阅 \(sub.id) (channel=\(sub.channel))")
            await refreshStatus()
        } catch {
            logger.log(.error, category: "SUBS", "删除订阅失败：\(error.localizedDescription)")
            lastStatusBanner = "删除订阅失败：\(error.localizedDescription)"
        }
    }

    func runCompanionAction(path: String, label: String) async {
        guard !config.companionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastStatusBanner = "未配置伴侣控制端地址"
            return
        }
        do {
            logger.log(.net, category: "COMPANION", "执行控制操作：\(label) (\(path))")
            let status = try await httpClient.sendCompanionAction(baseURL: config.companionBaseURL, apiKey: apiKey, path: path)
            companionStatus = status
            await refreshStatus()
        } catch {
            logger.log(.error, category: "COMPANION", "控制操作 \(label) 失败：\(error.localizedDescription)")
            lastStatusBanner = "\(label)失败：\(error.localizedDescription)"
        }
    }

    func runDiagnostics() async -> String {
        var lines: [String] = []
        lines.append("=== Dots Bridge 协议与连接自检 ===")

        do {
            let h = try await httpClient.checkHealth(baseURL: config.bridgeBaseURL)
            bridgeHealthy = (h.status == "ok")
            lines.append("[通过] Bridge /health -> \(h.status)")
        } catch {
            bridgeHealthy = false
            lines.append("[失败] Bridge /health -> \(error.localizedDescription)")
        }

        do {
            let subs = try await httpClient.listSubscriptions(baseURL: config.bridgeBaseURL, apiKey: apiKey)
            subscriptions = subs
            if subs.isEmpty {
                lines.append("[警告] /api/subscriptions -> 0 个活跃订阅（请在 ChatGPT 中让 Dot 订阅 app.message.created）")
            } else {
                lines.append("[通过] /api/subscriptions -> \(subs.count) 个活跃订阅：\(subs.map { "\($0.channel) (\($0.id.prefix(12))...)" }.joined(separator: ", "))")
            }
        } catch {
            lines.append("[失败] /api/subscriptions -> \(error.localizedDescription)")
        }

        do {
            let cursor = try await httpClient.getConsumerCursor(
                baseURL: config.bridgeBaseURL,
                apiKey: apiKey,
                consumerId: config.consumerId,
                channel: config.channel
            )
            currentCursor = cursor
            lines.append("[通过] /api/consumers/\(config.consumerId) -> cursor=\(cursor)")
        } catch {
            lines.append("[失败] /api/consumers/\(config.consumerId) -> \(error.localizedDescription)")
        }

        if !config.connectorBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                let ch = try await openaiClient.checkHealth(baseURL: config.connectorBaseURL)
                connectorHealthy = (ch.status == "ok")
                let models = try await openaiClient.listModels(baseURL: config.connectorBaseURL, apiKey: apiKey)
                lines.append("[通过] OpenAI Connector /health & /v1/models -> \(models.joined(separator: ", "))")
            } catch {
                connectorHealthy = false
                lines.append("[提示] OpenAI Connector 未就绪 -> \(error.localizedDescription)")
            }
        }

        let summary = lines.joined(separator: "\n")
        logger.log(.info, category: "DIAG", summary)
        return summary
    }

    // MARK: - Receiver Lifecycle (Native Polling / OpenAI WebSocket)

    func startReceiver() {
        stopReceiver()
        guard !apiKey.isEmpty else {
            receiverState = .error("缺少 API Key")
            logger.log(.warn, category: "RECV", "未填写 API Key，无法启动接收器")
            return
        }

        switch config.transportMode {
        case .nativeBridge, .openaiSSE, .openaiREST:
            startNativePollingReceiver()
            startPendingRequestMonitor()
        case .openaiWebSocket:
            startOpenAIWebSocketReceiver()
            startPendingRequestMonitor()
        }
    }

    func stopReceiver() {
        receiverTask?.cancel()
        receiverTask = nil
        requestMonitorTask?.cancel()
        requestMonitorTask = nil
        wsReconnectTask?.cancel()
        wsReconnectTask = nil
        wsSession.disconnect()
        receiverState = .disconnected
        logger.log(.info, category: "RECV", "接收器已停止")
    }

    func restartReceiver() {
        stopReceiver()
        startReceiver()
    }

    private func startNativePollingReceiver() {
        receiverState = .connecting
        let bridgeURL = config.bridgeBaseURL
        let key = apiKey
        let consumerId = config.consumerId
        let channel = config.channel
        let pollInterval = max(0.3, config.pollIntervalSeconds)
        let autoReconnect = config.autoReconnect

        logger.log(.info, category: "RECV", "启动原生轮询接收器 consumer_id=\(consumerId), channel=\(channel)")

        receiverTask = Task { [weak self] in
            guard let self else { return }
            var failures = 0
            var cursor = 0
            var initialized = false

            while !Task.isCancelled {
                do {
                    if !initialized {
                        cursor = try await self.httpClient.getConsumerCursor(
                            baseURL: bridgeURL,
                            apiKey: key,
                            consumerId: consumerId,
                            channel: channel
                        )
                        self.currentCursor = cursor
                        initialized = true
                        failures = 0
                        self.receiverState = .connected
                        self.logger.log(.event, category: "RECV", "已同步消费游标 consumer_id=\(consumerId) cursor=\(cursor)")
                    }

                    let batch = try await self.httpClient.listReceived(
                        baseURL: bridgeURL,
                        apiKey: key,
                        after: cursor,
                        limit: 100,
                        channel: channel
                    )

                    if self.receiverState != .connected {
                        self.receiverState = .connected
                    }
                    failures = 0

                    var previousCursor = cursor
                    for item in batch where item.sequence > cursor {
                        self.handleIncomingBridgeMessage(item, sourceMode: .nativeBridge)
                        let acked = try await self.httpClient.acknowledgeReceived(
                            baseURL: bridgeURL,
                            apiKey: key,
                            consumerId: consumerId,
                            sequence: item.sequence,
                            channel: channel
                        )
                        cursor = max(cursor, acked)
                        self.currentCursor = cursor
                        self.markMessageAcked(bridgeMessageId: item.id)
                        self.logger.log(.event, category: "ACK", "已确认消费 seq=\(item.sequence) msg_id=\(item.id) cursor=\(cursor)")
                    }

                    if batch.count < 100 || cursor == previousCursor {
                        previousCursor = cursor
                        try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                    }
                } catch is CancellationError {
                    break
                } catch let err as BridgeClientError {
                    if err.isRetryable && autoReconnect {
                        failures += 1
                        let delay = min(max(pollInterval, 0.5) * pow(2.0, Double(min(failures - 1, 6))), 30.0)
                        self.receiverState = .reconnecting(attempt: failures, reason: err.localizedDescription)
                        self.logger.log(.warn, category: "RECV", "轮询异常（\(err.localizedDescription)），\(String(format: "%.1f", delay))s 后第 \(failures) 次重连")
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } else {
                        self.receiverState = .error(err.localizedDescription)
                        self.logger.log(.error, category: "RECV", "不可恢复接收错误：\(err.localizedDescription)")
                        break
                    }
                } catch {
                    if autoReconnect {
                        failures += 1
                        let delay = min(max(pollInterval, 0.5) * pow(2.0, Double(min(failures - 1, 6))), 30.0)
                        self.receiverState = .reconnecting(attempt: failures, reason: error.localizedDescription)
                        self.logger.log(.warn, category: "RECV", "轮询网络异常：\(error.localizedDescription)，\(String(format: "%.1f", delay))s 后重连")
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } else {
                        self.receiverState = .error(error.localizedDescription)
                        break
                    }
                }
            }
        }
    }

    private func startOpenAIWebSocketReceiver() {
        receiverState = .connecting
        let connectorURL = config.connectorBaseURL
        let key = apiKey
        let consumerId = config.consumerId
        logger.log(.info, category: "WS", "连接 OpenAI Connector WebSocket: \(connectorURL)/v1/responses (consumer_id=\(consumerId))")

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.wsSession.connect(
                    baseURL: connectorURL,
                    apiKey: key,
                    consumerId: consumerId,
                    onEvent: { [weak self] event in
                        await MainActor.run {
                            self?.handleWebSocketEvent(event)
                        }
                    },
                    onDisconnect: { [weak self] reason in
                        await MainActor.run {
                            self?.handleWebSocketDisconnect(reason: reason)
                        }
                    }
                )
            } catch {
                self.receiverState = .error(error.localizedDescription)
                self.logger.log(.error, category: "WS", "WebSocket 连接失败：\(error.localizedDescription)")
                self.scheduleWebSocketReconnect(reason: error.localizedDescription)
            }
        }
    }

    private func handleWebSocketEvent(_ event: OpenAIWSEvent) {
        switch event {
        case .subscribed(let consumerId, let channel, let cursor):
            wsReconnectAttempts = 0
            currentCursor = cursor
            receiverState = .connected
            logger.log(.event, category: "WS", "dots.subscribed 成功 consumer_id=\(consumerId) channel=\(channel) cursor=\(cursor)")

        case .push(let received):
            handleIncomingBridgeMessage(received, sourceMode: .openaiWebSocket)
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.wsSession.sendPushAck(messageId: received.id)
                    self.logger.log(.event, category: "WS", "已发送 dots.push.ack message_id=\(received.id)")
                } catch {
                    self.logger.log(.error, category: "WS", "发送 dots.push.ack 失败：\(error.localizedDescription)")
                }
            }

        case .pushAcked(let messageId, let sequence):
            currentCursor = max(currentCursor, sequence)
            markMessageAcked(bridgeMessageId: messageId)
            logger.log(.event, category: "WS", "dots.push.acked message_id=\(messageId) seq=\(sequence)")

        case .progress(let streamId, let text, let itemId):
            let dedupId = "ws_prog_\(streamId ?? "none")_\(itemId)"
            guard recordSeenID(dedupId) else { return }
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .progress,
                text: text,
                timestamp: Date(),
                requestId: streamId,
                bridgeMessageId: itemId,
                transportMode: .openaiWebSocket
            )
            appendMessage(entry)
            logger.log(.event, category: "WS", "收到进度 commentary stream_id=\(streamId ?? "-") item_id=\(itemId)")

        case .finalReply(let streamId, let text, let requestId):
            if let streamId, let userEntryId = wsStreamToEntryId[streamId] {
                updateUserEntry(id: userEntryId, requestId: requestId, delivery: .accepted, reply: .replied, error: nil)
                wsStreamToEntryId.removeValue(forKey: streamId)
            }
            let dedupId = "ws_reply_\(requestId ?? streamId ?? UUID().uuidString)"
            guard recordSeenID(dedupId) else { return }
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .reply,
                text: text.isEmpty ? "(空回复)" : text,
                timestamp: Date(),
                requestId: requestId ?? streamId,
                transportMode: .openaiWebSocket
            )
            appendMessage(entry)
            logger.log(.event, category: "WS", "收到最终回复 request_id=\(requestId ?? "-") stream_id=\(streamId ?? "-")")

        case .cancelled(let streamId, let requestId, let supersededBy):
            if let streamId, let userEntryId = wsStreamToEntryId[streamId] {
                updateUserEntry(id: userEntryId, requestId: requestId, delivery: .accepted, reply: .cancelled, error: nil, supersededBy: supersededBy)
                wsStreamToEntryId.removeValue(forKey: streamId)
            }
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .cancel,
                text: supersededBy != nil ? "该请求已被新请求 \(supersededBy!) 替代并取消。" : "该请求已取消。",
                timestamp: Date(),
                requestId: requestId ?? streamId,
                supersededBy: supersededBy,
                transportMode: .openaiWebSocket
            )
            appendMessage(entry)
            logger.log(.event, category: "WS", "请求已取消 request_id=\(requestId ?? "-") superseded_by=\(supersededBy ?? "-")")

        case .failed(let streamId, let code, let message, let requestId):
            if let streamId, let userEntryId = wsStreamToEntryId[streamId] {
                let status: ReplyStatus = (code == "bridge_reply_timeout") ? .timedOutClient : .unknown
                updateUserEntry(id: userEntryId, requestId: requestId, delivery: nil, reply: status, error: "\(code): \(message)")
                wsStreamToEntryId.removeValue(forKey: streamId)
            }
            appendSystemMessage("WebSocket 响应失败 [\(code)]：\(message)", requestId: requestId)
            logger.log(.error, category: "WS", "response.failed code=\(code) request_id=\(requestId ?? "-") msg=\(message)")

        case .error(let code, let message, let status, let streamId):
            if let streamId, let userEntryId = wsStreamToEntryId[streamId] {
                updateUserEntry(id: userEntryId, requestId: nil, delivery: .failed, reply: .unknown, error: "\(code): \(message)")
                wsStreamToEntryId.removeValue(forKey: streamId)
            }
            appendSystemMessage("WebSocket 错误 (status=\(status ?? 0), code=\(code))：\(message)")
            logger.log(.error, category: "WS", "error status=\(status ?? 0) code=\(code) msg=\(message)")
        }
    }

    private func handleWebSocketDisconnect(reason: String?) {
        let desc = reason ?? "连接关闭"
        logger.log(.warn, category: "WS", "WebSocket 断开：\(desc)")
        if config.transportMode == .openaiWebSocket && config.autoReconnect {
            scheduleWebSocketReconnect(reason: desc)
        } else {
            receiverState = .disconnected
        }
    }

    private func scheduleWebSocketReconnect(reason: String) {
        guard config.autoReconnect, config.transportMode == .openaiWebSocket else { return }
        wsReconnectTask?.cancel()
        wsReconnectAttempts += 1
        let attempt = wsReconnectAttempts
        let delay = min(1.0 * pow(2.0, Double(min(attempt - 1, 5))), 30.0)
        receiverState = .reconnecting(attempt: attempt, reason: reason)
        logger.log(.warn, category: "WS", "将在 \(String(format: "%.1f", delay))s 后尝试第 \(attempt) 次 WebSocket 重连")

        wsReconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.startOpenAIWebSocketReceiver()
        }
    }

    // MARK: - Pending Request Delivery/Reply Monitor

    private func startPendingRequestMonitor() {
        requestMonitorTask?.cancel()
        requestMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { break }
                await self.pollPendingRequestStatuses()
            }
        }
    }

    private func pollPendingRequestStatuses() async {
        guard !apiKey.isEmpty else { return }
        let pendingEntries = messages.filter {
            $0.role == .user && $0.requestId != nil && $0.replyStatus == .pending
        }
        guard !pendingEntries.isEmpty else { return }

        let now = Date()
        for entry in pendingEntries {
            guard let reqId = entry.requestId else { continue }
            do {
                let status = try await httpClient.getMessage(baseURL: config.bridgeBaseURL, apiKey: apiKey, requestId: reqId)
                let delivery = DeliveryStatus(rawOrUnknown: status.deliveryStatus)
                var reply = ReplyStatus(rawOrUnknown: status.replyStatus)

                if reply == .pending && now.timeIntervalSince(entry.timestamp) > config.replyTimeoutSeconds {
                    reply = .timedOutClient
                    logger.log(.warn, category: "TIMEOUT", "请求 \(reqId) 超过客户端等待时间 \(Int(config.replyTimeoutSeconds))s（未取消，可点击继续查询）")
                }

                updateUserEntry(
                    id: entry.id,
                    requestId: reqId,
                    delivery: delivery,
                    reply: reply,
                    error: status.error,
                    supersededBy: status.supersededBy
                )

                // If native receiver wasn't active but Dot already replied, surface the reply safely once.
                if reply == .replied, let replyText = status.reply, !replyText.isEmpty {
                    let responses = try? await httpClient.listResponseMessages(baseURL: config.bridgeBaseURL, apiKey: apiKey, requestId: reqId)
                    if let responses, !responses.isEmpty {
                        for item in responses {
                            handleIncomingBridgeMessage(item, sourceMode: entry.transportMode ?? .nativeBridge)
                        }
                    }
                }
            } catch {
                logger.log(.warn, category: "STATUS", "查询请求 \(reqId) 状态失败：\(error.localizedDescription)")
            }
        }
    }

    func resumeCheckRequest(requestId: String) async {
        logger.log(.info, category: "RESUME", "手动恢复查询 request_id=\(requestId)（不会重复发送）")
        do {
            let status = try await httpClient.getMessage(baseURL: config.bridgeBaseURL, apiKey: apiKey, requestId: requestId)
            let delivery = DeliveryStatus(rawOrUnknown: status.deliveryStatus)
            let reply = ReplyStatus(rawOrUnknown: status.replyStatus)
            if let idx = messages.firstIndex(where: { $0.role == .user && $0.requestId == requestId }) {
                messages[idx].deliveryStatus = delivery
                messages[idx].replyStatus = reply
                messages[idx].deliveryError = status.error
                messages[idx].supersededBy = status.supersededBy
                persistence.saveChatHistory(messages)
            }
            let responses = try await httpClient.listResponseMessages(baseURL: config.bridgeBaseURL, apiKey: apiKey, requestId: requestId)
            for item in responses {
                handleIncomingBridgeMessage(item, sourceMode: .nativeBridge)
            }
            logger.log(.info, category: "RESUME", "查询完成 request_id=\(requestId) delivery=\(status.deliveryStatus) reply=\(status.replyStatus) responses=\(responses.count)")
        } catch {
            appendSystemMessage("恢复查询 \(requestId) 失败：\(error.localizedDescription)", requestId: requestId)
            logger.log(.error, category: "RESUME", "恢复查询失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Sending Messages

    func sendCurrentInput() async {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard !apiKey.isEmpty else {
            appendSystemMessage("请先在「配置」页面填写 API Key，再发送消息。")
            return
        }

        inputText = ""
        isSending = true
        defer { isSending = false }

        let userEntryId = UUID().uuidString
        let mode = config.transportMode
        let userEntry = ChatEntry(
            id: userEntryId,
            role: .user,
            text: text,
            timestamp: Date(),
            deliveryStatus: .queued,
            replyStatus: .pending,
            transportMode: mode
        )
        appendMessage(userEntry)

        switch mode {
        case .nativeBridge:
            await sendViaNativeBridge(text: text, userEntryId: userEntryId)
        case .openaiWebSocket:
            await sendViaOpenAIWebSocket(text: text, userEntryId: userEntryId)
        case .openaiSSE:
            await sendViaOpenAISSE(text: text, userEntryId: userEntryId)
        case .openaiREST:
            await sendViaOpenAIREST(text: text, userEntryId: userEntryId)
        }
    }

    private func sendViaNativeBridge(text: String, userEntryId: String) async {
        if receiverState == .disconnected {
            startReceiver()
        }
        let idempotencyKey = "ios-\(UUID().uuidString)"
        let subId = config.subscriptionId.trimmingCharacters(in: .whitespacesAndNewlines)
        logger.log(.net, category: "SEND", "POST /api/messages channel=\(config.channel) len=\(text.count)")
        do {
            let result = try await httpClient.sendMessage(
                baseURL: config.bridgeBaseURL,
                apiKey: apiKey,
                text: text,
                channel: config.channel,
                subscriptionId: subId.isEmpty ? nil : subId,
                metadata: ["source": "dots-bridge-ios", "consumer_id": config.consumerId],
                idempotencyKey: idempotencyKey
            )
            // IMPORTANT: HTTP 202 only means queued in SQLite, NEVER means Dot replied.
            updateUserEntry(
                id: userEntryId,
                requestId: result.requestId,
                eventId: result.eventId,
                delivery: DeliveryStatus(rawOrUnknown: result.deliveryStatus),
                reply: ReplyStatus(rawOrUnknown: result.replyStatus),
                error: result.error
            )
            logger.log(.net, category: "SEND", "HTTP 202 已入队（等待投递与 Dot 回复）request_id=\(result.requestId) event_id=\(result.eventId ?? "-") delivery=\(result.deliveryStatus)")
        } catch {
            updateUserEntry(id: userEntryId, requestId: nil, delivery: .failed, reply: .unknown, error: error.localizedDescription)
            appendSystemMessage("发送失败：\(error.localizedDescription)")
            logger.log(.error, category: "SEND", "POST /api/messages 失败：\(error.localizedDescription)")
        }
    }

    private func sendViaOpenAIWebSocket(text: String, userEntryId: String) async {
        if !wsSession.isConnected {
            startOpenAIWebSocketReceiver()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        wsTurnCounter += 1
        let streamId = "ios_turn_\(wsTurnCounter)"
        wsStreamToEntryId[streamId] = userEntryId
        logger.log(.net, category: "WS", "发送 response.create stream_id=\(streamId) len=\(text.count)")
        do {
            try await wsSession.sendResponseCreate(text: text, streamId: streamId)
            updateUserEntry(id: userEntryId, requestId: streamId, delivery: .delivering, reply: .pending, error: nil)
        } catch {
            wsStreamToEntryId.removeValue(forKey: streamId)
            updateUserEntry(id: userEntryId, requestId: nil, delivery: .failed, reply: .unknown, error: error.localizedDescription)
            appendSystemMessage("WebSocket 发送失败：\(error.localizedDescription)")
            logger.log(.error, category: "WS", "response.create 发送失败：\(error.localizedDescription)")
        }
    }

    private func sendViaOpenAISSE(text: String, userEntryId: String) async {
        let idempotencyKey = "ios-sse-\(UUID().uuidString)"
        logger.log(.net, category: "SSE", "POST /v1/chat/completions (stream=true) len=\(text.count)")
        Task { [weak self] in
            guard let self else { return }
            var capturedRequestId: String?
            do {
                try await self.openaiClient.streamChatSSE(
                    baseURL: self.config.connectorBaseURL,
                    apiKey: self.apiKey,
                    text: text,
                    timeout: self.config.replyTimeoutSeconds + 30,
                    idempotencyKey: idempotencyKey,
                    onRequestId: { [weak self] reqId in
                        await MainActor.run {
                            capturedRequestId = reqId
                            self?.updateUserEntry(id: userEntryId, requestId: reqId, delivery: .delivering, reply: .pending, error: nil)
                            self?.logger.log(.net, category: "SSE", "收到 X-Dots-Request-ID=\(reqId)")
                        }
                    },
                    onEvent: { [weak self] event in
                        await MainActor.run {
                            self?.handleSSEEvent(event, userEntryId: userEntryId)
                        }
                    }
                )
            } catch let err as BridgeClientError {
                if case .timeout(let reqId) = err {
                    let id = reqId ?? capturedRequestId
                    self.updateUserEntry(id: userEntryId, requestId: id, delivery: nil, reply: .timedOutClient, error: err.localizedDescription)
                } else {
                    self.updateUserEntry(id: userEntryId, requestId: capturedRequestId, delivery: .failed, reply: .unknown, error: err.localizedDescription)
                }
                self.appendSystemMessage("SSE 通信中断：\(err.localizedDescription)", requestId: capturedRequestId)
                self.logger.log(.error, category: "SSE", "SSE 错误：\(err.localizedDescription)")
            } catch {
                self.updateUserEntry(id: userEntryId, requestId: capturedRequestId, delivery: .failed, reply: .unknown, error: error.localizedDescription)
                self.appendSystemMessage("SSE 错误：\(error.localizedDescription)", requestId: capturedRequestId)
                self.logger.log(.error, category: "SSE", "SSE 异常：\(error.localizedDescription)")
            }
        }
    }

    private func sendViaOpenAIREST(text: String, userEntryId: String) async {
        let idempotencyKey = "ios-rest-\(UUID().uuidString)"
        logger.log(.net, category: "REST", "POST /v1/chat/completions (stream=false) len=\(text.count)")
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.openaiClient.sendChatREST(
                    baseURL: self.config.connectorBaseURL,
                    apiKey: self.apiKey,
                    text: text,
                    timeout: self.config.replyTimeoutSeconds + 30,
                    idempotencyKey: idempotencyKey
                )
                if result.cancelled {
                    self.updateUserEntry(id: userEntryId, requestId: result.requestId, delivery: .accepted, reply: .cancelled, error: nil, supersededBy: result.supersededBy)
                    let cancelEntry = ChatEntry(
                        id: UUID().uuidString,
                        role: .cancel,
                        text: result.supersededBy != nil ? "该请求已被 \(result.supersededBy!) 取代。" : "请求已取消。",
                        timestamp: Date(),
                        requestId: result.requestId,
                        supersededBy: result.supersededBy,
                        transportMode: .openaiREST
                    )
                    self.appendMessage(cancelEntry)
                } else {
                    self.updateUserEntry(id: userEntryId, requestId: result.requestId, delivery: .accepted, reply: .replied, error: nil)
                    let replyEntry = ChatEntry(
                        id: UUID().uuidString,
                        role: .reply,
                        text: result.text,
                        timestamp: Date(),
                        requestId: result.requestId,
                        transportMode: .openaiREST
                    )
                    self.appendMessage(replyEntry)
                }
                self.logger.log(.event, category: "REST", "REST 完成 request_id=\(result.requestId ?? "-") cancelled=\(result.cancelled)")
            } catch let err as BridgeClientError {
                if case .httpError(_, let code, _, let reqId) = err, code == "bridge_reply_timeout" {
                    self.updateUserEntry(id: userEntryId, requestId: reqId, delivery: nil, reply: .timedOutClient, error: err.localizedDescription)
                } else if case .timeout(let reqId) = err {
                    self.updateUserEntry(id: userEntryId, requestId: reqId, delivery: nil, reply: .timedOutClient, error: err.localizedDescription)
                } else {
                    self.updateUserEntry(id: userEntryId, requestId: nil, delivery: .failed, reply: .unknown, error: err.localizedDescription)
                }
                self.appendSystemMessage("REST 请求失败：\(err.localizedDescription)")
                self.logger.log(.error, category: "REST", "REST 失败：\(err.localizedDescription)")
            } catch {
                self.updateUserEntry(id: userEntryId, requestId: nil, delivery: .failed, reply: .unknown, error: error.localizedDescription)
                self.appendSystemMessage("REST 异常：\(error.localizedDescription)")
                self.logger.log(.error, category: "REST", "REST 异常：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Incoming Message Handling & Deduplication

    private func handleSSEEvent(_ event: OpenAISSEEvent, userEntryId: String) {
        if let msgId = event.messageId, !recordSeenID(msgId) {
            logger.log(.info, category: "DEDUP", "忽略重复 SSE 消息 msg_id=\(msgId)")
            return
        }
        switch event.kind {
        case .progress:
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .progress,
                text: event.text,
                timestamp: Date(),
                requestId: event.requestId,
                bridgeMessageId: event.messageId,
                sequence: event.sequence,
                transportMode: .openaiSSE
            )
            appendMessage(entry)
            logger.log(.event, category: "SSE", "progress seq=\(event.sequence ?? 0) request_id=\(event.requestId ?? "-")")
        case .reply:
            updateUserEntry(id: userEntryId, requestId: event.requestId, delivery: .accepted, reply: .replied, error: nil)
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .reply,
                text: event.text,
                timestamp: Date(),
                requestId: event.requestId,
                bridgeMessageId: event.messageId,
                sequence: event.sequence,
                transportMode: .openaiSSE
            )
            appendMessage(entry)
            logger.log(.event, category: "SSE", "reply seq=\(event.sequence ?? 0) request_id=\(event.requestId ?? "-")")
        case .cancel:
            updateUserEntry(id: userEntryId, requestId: event.requestId, delivery: .accepted, reply: .cancelled, error: nil, supersededBy: event.supersededBy)
            let entry = ChatEntry(
                id: UUID().uuidString,
                role: .cancel,
                text: event.supersededBy != nil ? "该请求已被新请求 \(event.supersededBy!) 取代。" : "该请求已取消。",
                timestamp: Date(),
                requestId: event.requestId,
                bridgeMessageId: event.messageId,
                sequence: event.sequence,
                supersededBy: event.supersededBy,
                transportMode: .openaiSSE
            )
            appendMessage(entry)
            logger.log(.event, category: "SSE", "cancel request_id=\(event.requestId ?? "-") superseded_by=\(event.supersededBy ?? "-")")
        case .push:
            break
        }
    }

    func handleIncomingBridgeMessage(_ received: ReceivedBridgeMessage, sourceMode: TransportMode) {
        guard recordSeenID(received.id) else {
            logger.log(.info, category: "DEDUP", "跳过重复收据 msg_id=\(received.id) seq=\(received.sequence) kind=\(received.kind.rawValue)")
            return
        }

        let role: ChatEntryRole
        var displayText = received.text

        switch received.kind {
        case .progress:
            role = .progress
        case .reply:
            role = .reply
            if let reqId = received.requestId {
                markUserRequestReplied(requestId: reqId)
            }
        case .push:
            role = .push
        case .cancel:
            role = .cancel
            if let by = received.supersededBy {
                displayText = "请求 \(received.requestId ?? "-") 已被新请求 \(by) 取代。"
            } else {
                displayText = "请求 \(received.requestId ?? "-") 已取消。"
            }
            if let reqId = received.requestId {
                markUserRequestCancelled(requestId: reqId, supersededBy: received.supersededBy)
            }
        }

        let entry = ChatEntry(
            id: UUID().uuidString,
            role: role,
            text: displayText,
            timestamp: ISO8601DateParser.parse(received.receivedAt) ?? Date(),
            requestId: received.requestId,
            bridgeMessageId: received.id,
            sequence: received.sequence,
            supersededBy: received.supersededBy,
            transportMode: sourceMode,
            acked: false
        )
        appendMessage(entry)
        logger.log(.event, category: "RECV", "收到 \(received.kind.rawValue) seq=\(received.sequence) msg_id=\(received.id) request_id=\(received.requestId ?? "null")")
    }

    // MARK: - Helpers

    private func recordSeenID(_ id: String) -> Bool {
        if seenMessageIDs.contains(id) {
            return false
        }
        seenMessageIDs.insert(id)
        persistence.saveSeenMessageIDs(seenMessageIDs)
        return true
    }

    private func appendMessage(_ entry: ChatEntry) {
        messages.append(entry)
        persistence.saveChatHistory(messages)
    }

    private func appendSystemMessage(_ text: String, requestId: String? = nil) {
        let entry = ChatEntry(
            id: UUID().uuidString,
            role: .system,
            text: text,
            timestamp: Date(),
            requestId: requestId
        )
        appendMessage(entry)
    }

    private func updateUserEntry(
        id: String,
        requestId: String?,
        eventId: String? = nil,
        delivery: DeliveryStatus?,
        reply: ReplyStatus?,
        error: String?,
        supersededBy: String? = nil
    ) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        if let requestId { messages[idx].requestId = requestId }
        if let eventId { messages[idx].eventId = eventId }
        if let delivery { messages[idx].deliveryStatus = delivery }
        if let reply { messages[idx].replyStatus = reply }
        if let error { messages[idx].deliveryError = error }
        if let supersededBy { messages[idx].supersededBy = supersededBy }
        persistence.saveChatHistory(messages)
    }

    private func markUserRequestReplied(requestId: String) {
        if let idx = messages.firstIndex(where: { $0.role == .user && $0.requestId == requestId }) {
            messages[idx].deliveryStatus = .accepted
            messages[idx].replyStatus = .replied
            persistence.saveChatHistory(messages)
        }
    }

    private func markUserRequestCancelled(requestId: String, supersededBy: String?) {
        if let idx = messages.firstIndex(where: { $0.role == .user && $0.requestId == requestId }) {
            messages[idx].replyStatus = .cancelled
            messages[idx].supersededBy = supersededBy
            persistence.saveChatHistory(messages)
        }
    }

    private func markMessageAcked(bridgeMessageId: String) {
        if let idx = messages.firstIndex(where: { $0.bridgeMessageId == bridgeMessageId }) {
            messages[idx].acked = true
            persistence.saveChatHistory(messages)
        }
    }

    func clearChatHistory(resetDedup: Bool = false) {
        messages.removeAll()
        persistence.saveChatHistory(messages)
        if resetDedup {
            seenMessageIDs.removeAll()
            persistence.saveSeenMessageIDs(seenMessageIDs)
        }
        logger.log(.info, category: "STORAGE", "已清空本地聊天记录（resetDedup=\(resetDedup)）")
    }

    func exportChatHistory() -> String {
        persistence.exportHistoryText(messages)
    }
}
