import Foundation

public struct MeetingLifecycleEvent: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case finalized
        case titled
        case updated
    }

    public static let notificationName = Notification.Name("org.listen.app.meetingLifecycle")
    public static let schemaVersion = 1

    public let kind: Kind
    public let meetingID: MeetingID
    public let status: MeetingStatus
    public let revision: Int
    public let titleSource: MeetingTitleSource?
    public let timestamp: Date

    public init(kind: Kind, meetingID: MeetingID, status: MeetingStatus, revision: Int,
                titleSource: MeetingTitleSource? = nil, timestamp: Date = Date()) {
        self.kind = kind
        self.meetingID = meetingID
        self.status = status
        self.revision = revision
        self.titleSource = titleSource
        self.timestamp = timestamp
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func parseTimestamp(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: raw)
    }

    public var userInfo: [String: Any] {
        var payload: [String: Any] = [
            "schemaVersion": Self.schemaVersion,
            "kind": kind.rawValue,
            "meetingID": meetingID.description,
            "status": status.rawValue,
            "revision": revision,
            "timestamp": Self.formatTimestamp(timestamp),
        ]
        if let titleSource {
            payload["titleSource"] = titleSource.rawValue
        }
        return payload
    }

    public static func from(userInfo: [AnyHashable: Any]?) -> MeetingLifecycleEvent? {
        guard let userInfo,
              let version = userInfo["schemaVersion"] as? Int, version == Self.schemaVersion,
              let rawKind = userInfo["kind"] as? String, let kind = Kind(rawValue: rawKind),
              let rawID = userInfo["meetingID"] as? String, let meetingID = MeetingID(rawValue: rawID),
              let rawStatus = userInfo["status"] as? String, let status = MeetingStatus(rawValue: rawStatus),
              let revision = userInfo["revision"] as? Int,
              let rawTimestamp = userInfo["timestamp"] as? String,
              let timestamp = Self.parseTimestamp(rawTimestamp) else {
            return nil
        }
        let titleSource = (userInfo["titleSource"] as? String).flatMap(MeetingTitleSource.init(rawValue:))
        return MeetingLifecycleEvent(
            kind: kind,
            meetingID: meetingID,
            status: status,
            revision: revision,
            titleSource: titleSource,
            timestamp: timestamp
        )
    }
}

public enum DistributedMeetingEventPublisher {
    public static func publish(_ event: MeetingLifecycleEvent) {
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(
            MeetingLifecycleEvent.notificationName,
            object: event.meetingID.description,
            userInfo: event.userInfo,
            deliverImmediately: true
        )
        #endif
    }
}
