import XCTest
@testable import DotsBridge

final class ChatPresentationTests: XCTestCase {
    private func item(_ role: ChatEntryRole = .user, at time: TimeInterval = 0,
                      request: String? = "REQ_a") -> ChatEntry {
        ChatEntry(id: UUID().uuidString, role: role, text: "下午的 Schedule", timestamp: Date(timeIntervalSince1970: time),
                  requestId: request, eventId: "event_3", bridgeMessageId: "receipt_4")
    }

    func testDeliveryAndReplyAreIndependent() {
        var message = item()
        message.deliveryStatus = .accepted
        message.replyStatus = .pending
        XCTAssertEqual(message.deliveryLabel, "Webhook 已接收")
        XCTAssertEqual(message.replyLabel, "等待回复")
        XCTAssertTrue(message.canRefresh)
        message.replyStatus = .timedOutClient
        XCTAssertTrue(message.canRefresh)
        message.replyStatus = .replied
        XCTAssertEqual(message.replyLabel, "已回复")
        XCTAssertFalse(message.canRefresh)
        message.replyStatus = .cancelled
        XCTAssertFalse(message.canRefresh)
        message.replyStatus = .pending
        message.requestId = nil
        XCTAssertFalse(message.canRefresh)
    }

    func testMessagesGroupWithinFiveMinutesButNeverAcrossMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertTrue(item().groups(with: item(at: 299, request: "other"), calendar: calendar))
        XCTAssertFalse(item().groups(with: item(at: 300), calendar: calendar))
        XCTAssertFalse(item(at: 86399).groups(with: item(at: 86400), calendar: calendar))
        XCTAssertFalse(item(at: 6).groups(with: item(at: 5), calendar: calendar))
        XCTAssertFalse(item().groups(with: nil, calendar: calendar))
    }

    func testEventKindsAndIndependentRequestsStaySeparate() {
        XCTAssertFalse(item(.system).groups(with: item(.system)))
        XCTAssertFalse(item(.progress).groups(with: item(.reply)))
        XCTAssertFalse(item(.progress).groups(with: item(.progress, request: "REQ_b")))
        XCTAssertTrue(item(.progress).groups(with: item(.progress)))
        XCTAssertEqual(Set([ChatEntryRole.progress, .reply, .push, .cancel].map(\.title)).count, 4)
    }

    func testSearchUnderstandsContentAndIdentifiers() {
        for query in ["", " 下午 ", "SCHEDULE", "req_A", "EVENT_3", "receipt_4", "任务进度"] {
            XCTAssertTrue(item(.progress).matches(query), query)
        }
        XCTAssertFalse(item(.reply).matches("任务进度"))
        XCTAssertFalse(item(request: nil).matches("REQ_a"))
    }

    func testReadingHistoryDoesNotJumpToIncomingMessages() {
        var state = TimelinePosition()
        XCTAssertTrue(state.appended(1, sent: false))
        state.update(distance: 110)
        XCTAssertFalse(state.appended(2, sent: false))
        XCTAssertFalse(state.appended(1, sent: false))
        XCTAssertEqual(state.unread, 3)
        state.update(distance: 10)
        XCTAssertTrue(state.following)
        XCTAssertEqual(state.unread, 0)
        state.update(distance: 240)
        XCTAssertTrue(state.appended(1, sent: true))
        XCTAssertTrue(state.following)
        XCTAssertEqual(state.unread, 0)
    }

    func testSendPulseHasOneDipAndNoOvershoot() {
        let scales = (0...100).map { SendScale.value(at: Double($0) / 100) }
        XCTAssertEqual(scales[0], 1, accuracy: 0.0001)
        XCTAssertEqual(scales[30], 0.9, accuracy: 0.0001)
        XCTAssertEqual(scales[100], 1, accuracy: 0.0001)
        for i in 1...30 { XCTAssertLessThanOrEqual(scales[i], scales[i - 1]) }
        for i in 31...100 { XCTAssertGreaterThanOrEqual(scales[i], scales[i - 1]) }
    }
}
