import XCTest
@testable import DotsBridge

final class DotsBridgeTests: XCTestCase {

    func testDecodeAllFourReceivedMessageKinds() throws {
        let json = """
        {
          "messages": [
            {
              "sequence": 1,
              "id": "msg_prog_1",
              "kind": "progress",
              "request_id": "req_100",
              "channel": "default",
              "text": "正在分析日程...",
              "received_at": "2026-12-28T10:00:00Z"
            },
            {
              "sequence": 2,
              "id": "msg_reply_1",
              "kind": "reply",
              "request_id": "req_100",
              "channel": "default",
              "text": "已完成日程整理。",
              "received_at": "2026-12-28T10:00:05Z"
            },
            {
              "sequence": 3,
              "id": "msg_push_1",
              "kind": "push",
              "request_id": null,
              "channel": "default",
              "text": "提醒：15 分钟后有会议。",
              "received_at": "2026-12-28T10:01:00Z"
            },
            {
              "sequence": 4,
              "id": "msg_cancel_1",
              "kind": "cancel",
              "request_id": "req_101",
              "channel": "default",
              "text": "",
              "received_at": "2026-12-28T10:02:00Z",
              "superseded_by": "req_102"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(ReceivedMessagesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.messages.count, 4)
        XCTAssertEqual(decoded.messages[0].kind, .progress)
        XCTAssertEqual(decoded.messages[1].kind, .reply)
        XCTAssertEqual(decoded.messages[2].kind, .push)
        XCTAssertNil(decoded.messages[2].requestId)
        XCTAssertEqual(decoded.messages[3].kind, .cancel)
        XCTAssertEqual(decoded.messages[3].supersededBy, "req_102")
    }

    func testDeliveryAcceptedIsNotConfusedWithDotReply() throws {
        let json = """
        {
          "request_id": "req_abc",
          "event_id": "evt_xyz",
          "subscription_id": "sub_1",
          "channel": "default",
          "text": "Hello Dot",
          "delivery_status": "accepted",
          "attempts": 1,
          "status_code": 200,
          "error": null,
          "reply_status": "pending",
          "reply": null,
          "replied_at": null
        }
        """
        let status = try JSONDecoder().decode(BridgeMessageStatus.self, from: Data(json.utf8))
        XCTAssertEqual(DeliveryStatus(rawOrUnknown: status.deliveryStatus), .accepted)
        XCTAssertEqual(ReplyStatus(rawOrUnknown: status.replyStatus), .pending)
        XCTAssertNil(status.reply)
    }

    func testOpenAISSEProgressReplyAndCancelParsing() throws {
        let progressLine = """
        {"id":"chatcmpl-req_1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"步骤1\\n\\n"},"finish_reason":null}],"dots_bridge":{"kind":"progress","request_id":"req_1","message_id":"m1","sequence":10}}
        """
        let prog = try OpenAIConnectorClient.parseSSEDataLine(progressLine, fallbackRequestId: nil)
        XCTAssertEqual(prog?.kind, .progress)
        XCTAssertEqual(prog?.text, "步骤1")
        XCTAssertEqual(prog?.messageId, "m1")
        XCTAssertEqual(prog?.sequence, 10)

        let cancelLine = """
        {"id":"chatcmpl-req_1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":""},"finish_reason":null}],"dots_bridge":{"kind":"cancel","request_id":"req_1","message_id":"m2","sequence":11,"superseded_by":"req_2"}}
        """
        let cancel = try OpenAIConnectorClient.parseSSEDataLine(cancelLine, fallbackRequestId: nil)
        XCTAssertEqual(cancel?.kind, .cancel)
        XCTAssertEqual(cancel?.supersededBy, "req_2")
    }

    func testOpenAIRESTCancellationParsing() throws {
        let restJSON = """
        {
          "id": "chatcmpl-req_1",
          "object": "chat.completion",
          "choices": [{"index": 0, "message": {"role": "assistant", "content": ""}, "finish_reason": "stop"}],
          "dots_bridge": {"kind": "cancel", "request_id": "req_1", "superseded_by": "req_2"}
        }
        """
        let parsed = try OpenAIConnectorClient.parseRESTResponse(data: Data(restJSON.utf8), headerRequestId: "req_1")
        XCTAssertTrue(parsed.cancelled)
        XCTAssertEqual(parsed.supersededBy, "req_2")
    }

    func testWebSocketFrameParsingForPushProgressAndReply() {
        let ws = OpenAIWebSocketSession()

        let subEvent = ws.parseWSFrame(#"{"type":"dots.subscribed","consumer_id":"ios-1","channel":"default","cursor":5}"#)
        if case .subscribed(let cid, let ch, let cursor) = subEvent {
            XCTAssertEqual(cid, "ios-1")
            XCTAssertEqual(ch, "default")
            XCTAssertEqual(cursor, 5)
        } else {
            XCTFail("Expected dots.subscribed")
        }

        let pushEvent = ws.parseWSFrame(#"{"type":"dots.push","consumer_id":"ios-1","message":{"sequence":6,"id":"push_6","kind":"push","request_id":null,"channel":"default","text":"主动通知","received_at":"2026-12-28T10:00:00Z"}}"#)
        if case .push(let msg) = pushEvent {
            XCTAssertEqual(msg.id, "push_6")
            XCTAssertEqual(msg.text, "主动通知")
            XCTAssertNil(msg.requestId)
        } else {
            XCTFail("Expected dots.push")
        }

        _ = ws.parseWSFrame(#"{"type":"response.output_item.added","stream_id":"t1","item":{"id":"item_1","phase":"commentary"}}"#)
        _ = ws.parseWSFrame(#"{"type":"response.output_text.delta","stream_id":"t1","item_id":"item_1","delta":"处理中"}"#)
        let progEvent = ws.parseWSFrame(#"{"type":"response.output_item.done","stream_id":"t1","item":{"id":"item_1","phase":"commentary"}}"#)
        if case .progress(let sid, let text, _) = progEvent {
            XCTAssertEqual(sid, "t1")
            XCTAssertEqual(text, "处理中")
        } else {
            XCTFail("Expected commentary progress event")
        }

        let doneEvent = ws.parseWSFrame(#"{"type":"response.completed","stream_id":"t1","response":{"status":"completed","metadata":{"dots_bridge_request_id":"req_9"},"output":[{"phase":"final_answer","content":[{"type":"output_text","text":"最终答案"}]}]}}"#)
        if case .finalReply(let sid, let text, let reqId) = doneEvent {
            XCTAssertEqual(sid, "t1")
            XCTAssertEqual(text, "最终答案")
            XCTAssertEqual(reqId, "req_9")
        } else {
            XCTFail("Expected finalReply event")
        }
    }

    func testDebugLoggerRedactsSecretsAndBearerTokens() {
        let raw = "Authorization: Bearer super_secret_token_123456 and key=my_private_api_key_999"
        let redacted = DebugLogger.redact(raw, secrets: ["my_private_api_key_999"])
        XCTAssertFalse(redacted.contains("super_secret_token_123456"))
        XCTAssertFalse(redacted.contains("my_private_api_key_999"))
        XCTAssertTrue(redacted.contains("***REDACTED***"))
    }

    @MainActor
    func testIncomingMessageDeduplicationPersists() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DotsBridgeTests-\(UUID().uuidString)")
        let persistence = LocalPersistence(baseDirectory: tempDir)
        let vm = DotsBridgeViewModel(persistence: persistence)
        let msg = ReceivedBridgeMessage(
            sequence: 1,
            id: "unique_receipt_id",
            kind: .push,
            requestId: nil,
            channel: "default",
            text: "仅显示一次",
            receivedAt: "2026-12-28T10:00:00Z",
            supersededBy: nil
        )
        vm.handleIncomingBridgeMessage(msg, sourceMode: .nativeBridge)
        vm.handleIncomingBridgeMessage(msg, sourceMode: .nativeBridge)
        XCTAssertEqual(vm.messages.count, 1)
        try? FileManager.default.removeItem(at: tempDir)
    }
}
