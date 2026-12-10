import Foundation
import Testing
@testable import ListenCore

struct WorkspacePresentationTests {
    @Test func groupsHistoryByDayWeekAndDescendingMonth() {
        let calendar = calendar(in: TimeZone(secondsFromGMT: 0)!)
        let now = date(2026, 12, 10, hour: 12, in: calendar)
        let today = meeting(at: date(2026, 12, 10, in: calendar))
        let yesterday = meeting(at: date(2026, 12, 9, in: calendar))
        let tuesday = meeting(at: date(2026, 12, 8, in: calendar))
        let monday = meeting(at: date(2026, 12, 7, in: calendar))
        let lastSunday = meeting(at: date(2026, 12, 6, in: calendar))
        let november = meeting(at: date(2026, 11, 30, in: calendar))
        let lastDecember = meeting(at: date(2025, 12, 21, in: calendar))
        let sections = HistorySection.group([lastDecember, today, yesterday, november, tuesday, monday, lastSunday],
                                            relativeTo: now, calendar: calendar)

        #expect(sections.map { $0.group.title(calendar: calendar, locale: Locale(identifier: "en_US")) } ==
                ["Today", "Yesterday", "This Week", "December 2026", "November 2026", "December 2025"])
        #expect(sections.map { $0.meetings.map(\.meetingID) } ==
                [[today.meetingID], [yesterday.meetingID], [tuesday.meetingID, monday.meetingID],
                 [lastSunday.meetingID], [november.meetingID], [lastDecember.meetingID]])
    }

    @Test func yesterdayRemainsSeparateAcrossAWeekAndMonthBoundary() {
        let calendar = calendar(in: TimeZone(secondsFromGMT: -8 * 3_600)!)
        let now = date(2026, 6, 1, hour: 1, in: calendar)
        let yesterday = meeting(at: date(2026, 5, 31, hour: 23, in: calendar))
        let saturday = meeting(at: date(2026, 5, 30, in: calendar))

        let sections = HistorySection.group([saturday, yesterday], relativeTo: now, calendar: calendar)

        #expect(sections.map(\.group) == [.yesterday, .month(date(2026, 5, 1, in: calendar))])
    }

    @Test func showsPrivateFilterOnlyWhenHistoryContainsAPrivateMeeting() {
        let standard = meeting(at: .distantPast)
        let privateMeeting = meeting(at: .distantPast, isPrivate: true)
        let history = [standard, privateMeeting]

        #expect(!HistoryFilter.isVisible(for: []))
        #expect(!HistoryFilter.isVisible(for: [standard]))
        #expect(HistoryFilter.isVisible(for: history))
        #expect(HistoryFilter.isVisible(for: [privateMeeting]))
        #expect(HistoryFilter.all.apply(to: history).map(\.meetingID) == history.map(\.meetingID))
        #expect(HistoryFilter.privateOnly.apply(to: history).map(\.meetingID) == [privateMeeting.meetingID])
        #expect(HistoryFilter.privateOnly.apply(to: [standard]).isEmpty)
    }

    @Test(arguments: [false, true])
    func placesEachCaptureSignalOnOneSurface(floatingEnabled: Bool) {
        let surface = CaptureSurface(floatingEnabled: floatingEnabled)

        #expect((surface == .floating) == floatingEnabled)
        #expect((surface == .inWindow) == !floatingEnabled)
    }

    private func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0, in calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func meeting(at date: Date, isPrivate: Bool = false) -> MeetingManifest {
        MeetingManifest(id: MeetingID(), title: "Meeting", startedAt: date, privacyMode: isPrivate,
                        captureMode: .onlineSolo, sttEngine: "test", participants: [])
    }
}
