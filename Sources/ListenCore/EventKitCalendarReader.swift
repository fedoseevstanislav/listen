import EventKit
import Foundation

@MainActor
public final class EventKitCalendarReader {
    private let store = EKEventStore()

    public init() {}

    public func requestAccess() async throws -> Bool {
        try await store.requestFullAccessToEvents()
    }

    public func events(from start: Date, to end: Date) -> [CalendarEvent] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate,
                  let identifier = event.calendarItemExternalIdentifier ?? event.eventIdentifier else { return nil }
            let id = CalendarEvent.occurrenceID(uid: identifier, start: event.occurrenceDate ?? start)
            return CalendarEvent(id: id, title: event.title ?? "Calendar event", startsAt: start,
                                 endsAt: end, isAllDay: event.isAllDay, meetingURL: event.url,
                                 attendeeNames: event.attendees?.compactMap { $0.isCurrentUser ? nil : $0.name } ?? [])
        }
    }
}
