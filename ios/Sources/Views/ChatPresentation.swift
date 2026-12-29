import Foundation

extension ChatEntryRole {
    var title: String {
        switch self {
        case .user: return "我"
        case .reply: return "Dot 回复"
        case .progress: return "任务进度"
        case .push: return "主动推送"
        case .cancel: return "请求取消"
        case .system: return "系统提示"
        }
    }

    var icon: String {
        switch self {
        case .user: return "person.fill"
        case .reply: return "bubble.left.fill"
        case .progress: return "hourglass"
        case .push: return "bell.fill"
        case .cancel: return "xmark.circle.fill"
        case .system: return "info.circle"
        }
    }
}

extension ChatEntry {
    func groups(with next: ChatEntry?, calendar: Calendar = .current) -> Bool {
        guard let next, role == next.role, role != .system,
              calendar.isDate(timestamp, inSameDayAs: next.timestamp) else { return false }
        let gap = next.timestamp.timeIntervalSince(timestamp)
        return gap >= 0 && gap < 300 && (role == .user || requestId == next.requestId)
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [text, requestId, bridgeMessageId, eventId, role.title]
            .contains { $0?.localizedCaseInsensitiveContains(term) == true }
    }

    var canRefresh: Bool {
        role == .user && requestId != nil && (replyStatus == .pending || replyStatus == .timedOutClient)
    }

    var deliveryLabel: String? {
        switch deliveryStatus {
        case .queued: return "已入队"
        case .delivering: return "投递中"
        case .accepted: return "Webhook 已接收"
        case .failed: return "投递失败"
        case .cancelled: return "投递取消"
        case .unknown: return "投递未知"
        case nil: return nil
        }
    }

    var replyLabel: String? {
        switch replyStatus {
        case .pending: return "等待回复"
        case .replied: return "已回复"
        case .expired: return "回复过期"
        case .cancelled: return "已取消"
        case .timedOutClient: return "等待超时"
        case .unknown: return "回复未知"
        case nil: return nil
        }
    }
}

struct TimelinePosition {
    private(set) var following = true
    private(set) var unread = 0

    mutating func update(distance: CGFloat) {
        following = distance <= 60
        if following { unread = 0 }
    }

    mutating func appended(_ count: Int, sent: Bool) -> Bool {
        if sent || following {
            self = TimelinePosition()
            return true
        }
        unread += max(0, count)
        return false
    }
}

// Two critically damped phases, normalized so both meet exactly at the minimum.
enum SendScale {
    static func value(at progress: Double) -> Double {
        let time = min(1, max(0, progress))
        let down = time <= 0.3
        let phase = down ? time / 0.3 : (time - 0.3) / 0.7
        let response = (1 - (1 + 9 * phase) * exp(-9 * phase)) / (1 - 10 * exp(-9.0))
        return down ? 1 - 0.1 * response : 0.9 + 0.1 * response
    }
}
