import Foundation

public enum HistoryFilter: Hashable, Sendable {
    case all, privateOnly

    public static func isVisible(for meetings: [MeetingManifest]) -> Bool {
        meetings.contains(where: \.privacyMode)
    }

    public func apply(to meetings: [MeetingManifest]) -> [MeetingManifest] {
        switch self {
        case .all: meetings
        case .privateOnly: meetings.filter(\.privacyMode)
        }
    }
}

public enum MeetingDateGroup: Hashable, Sendable {
    case today, yesterday, thisWeek, month(Date)

    private static let formatterLock = NSLock()
    nonisolated(unsafe) private static var monthFormatters: [String: DateFormatter] = [:]

    public func title(calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .thisWeek: return "This Week"
        case .month(let start):
            let key = "\(locale.identifier)|\(calendar.identifier)|\(calendar.timeZone.identifier)"
            Self.formatterLock.lock()
            defer { Self.formatterLock.unlock() }
            let formatter: DateFormatter
            if let existing = Self.monthFormatters[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.locale = locale
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.dateFormat = "MMMM yyyy"
                if Self.monthFormatters.count >= 16 {
                    Self.monthFormatters.removeAll(keepingCapacity: true)
                }
                Self.monthFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: start)
        }
    }
}

public struct HistorySection: Identifiable, Sendable {
    public var id: MeetingDateGroup { group }
    public let group: MeetingDateGroup
    public let meetings: [MeetingManifest]

    public static func group(_ meetings: [MeetingManifest], relativeTo now: Date,
                             calendar: Calendar = .current) -> [Self] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let grouped = Dictionary(grouping: meetings) { meeting -> MeetingDateGroup in
            let date = meeting.startedAt
            if calendar.isDate(date, inSameDayAs: today) { return .today }
            if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
            if let week, date >= week.start && date < today { return .thisWeek }
            return .month(calendar.dateInterval(of: .month, for: date)?.start ?? calendar.startOfDay(for: date))
        }
        let months = grouped.keys.compactMap { group -> Date? in
            if case .month(let start) = group { return start }
            return nil
        }.sorted(by: >)
        let orderedGroups = [.today, .yesterday, .thisWeek] + months.map(MeetingDateGroup.month)
        return orderedGroups.compactMap { group in
            grouped[group].map { Self(group: group, meetings: $0) }
        }
    }
}

public enum CaptureSurface: Equatable, Sendable {
    case inWindow, floating

    public init(floatingEnabled: Bool) {
        self = floatingEnabled ? .floating : .inWindow
    }
}
