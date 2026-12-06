import CryptoKit
import Foundation
import Testing
@testable import ListenCore

@Suite
struct CalendarAndTriggerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let first = CalendarAccount(id: "first", label: "Work")
    private let second = CalendarAccount(id: "second", label: "Personal")

    private actor Transport: HTTPTransport {
        struct Call: Sendable {
            let bearer: String
            let cursor: String?
            let page: String?
            let hasTimeBounds: Bool
        }

        private(set) var calls: [Call] = []
        let items: [String: String]
        let replies: [String: String]

        init(items: [String: String], replies: [String: String] = [:]) {
            self.items = items
            self.replies = replies
        }

        func send(_ request: URLRequest, uploadingFile file: URL?) throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let bearer = try #require(request.value(forHTTPHeaderField: "Authorization"))
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = query.first { $0.name == "syncToken" }?.value
            let page = query.first { $0.name == "pageToken" }?.value
            calls.append(Call(bearer: bearer, cursor: cursor, page: page,
                              hasTimeBounds: query.contains { $0.name == "timeMin" || $0.name == "timeMax" }))
            let account = bearer.replacingOccurrences(of: "Bearer ", with: "")
            let key = [account, cursor ?? "full", page ?? "first"].joined(separator: "/")
            let body = replies[key] ?? "{\"items\":[\(items[account] ?? "")],\"nextSyncToken\":\"\(account)-sync\"}"
            let status = body.isEmpty ? 410 : 200
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(body.utf8), response)
        }
    }

    private func tokenStore() async -> InMemoryKeychainTokenStore {
        let store = InMemoryKeychainTokenStore()
        for account in [first, second] {
            await store.save(CalendarTokens(accessToken: account.id, refreshToken: "refresh-\(account.id)",
                                            expiresAt: now.addingTimeInterval(3_600)), accountID: account.id)
        }
        return store
    }

    @Test
    func mergeUsesOccurrenceIdentityAndIndependentIncrementalCursors() async throws {
        let shared = eventJSON(id: "first-copy", uid: "shared", at: 120, title: "Planning")
        let duplicate = eventJSON(id: "second-copy", uid: "shared", at: 120, title: "Planning")
        let other = eventJSON(id: "recurring-copy", uid: "shared", at: 2_400, title: "Planning")
        let new = eventJSON(id: "new-item", uid: "new", at: 3_600, title: "Review")
        let transport = Transport(items: ["first": shared, "second": "\(duplicate),\(other)"], replies: [
            "first/first-sync/first": #"{"items":[{"id":"first-copy","status":"cancelled"}],"nextPageToken":"more"}"#,
            "first/first-sync/more": "{\"items\":[\(new)],\"nextSyncToken\":\"first-next\"}",
            "second/second-sync/first": #"{"items":[],"nextSyncToken":"second-next"}"#,
        ])
        let client = GoogleCalendarClient(clientID: "client", tokenStore: await tokenStore(), transport: transport)
        let initial = try await client.sync(accounts: [first, second], now: now)
        #expect(initial.map(\.startsAt) == [now.addingTimeInterval(120), now.addingTimeInterval(2_400)])
        let incremented = try await client.sync(accounts: [first, second], now: now)
        #expect(incremented.map(\.title) == ["Planning", "Planning", "Review"])
        #expect(await client.cachedEvents(for: [first]).map(\.title) == ["Review"])
        let calls = await transport.calls
        #expect(calls.count == 5)
        let initialBounded = calls.filter { $0.cursor == nil }.allSatisfy(\.hasTimeBounds)
        let incrementalUnbounded = calls.filter { $0.cursor != nil }.allSatisfy { !$0.hasTimeBounds }
        #expect(initialBounded)
        #expect(incrementalUnbounded)
        #expect(calls.filter { $0.bearer == "Bearer first" }.map(\.cursor) == [nil, "first-sync", "first-sync"])
        #expect(calls.contains { $0.cursor == "first-sync" && $0.page == "more" })
        #expect(calls.filter { $0.bearer == "Bearer second" }.map(\.cursor) == [nil, "second-sync"])
    }

    @Test
    func expiredSyncTokenPerformsOneFullReload() async throws {
        let item = eventJSON(id: "event", uid: "event", at: 120, title: "Planning")
        let transport = Transport(items: ["first": item], replies: ["first/first-sync/first": ""])
        let client = GoogleCalendarClient(clientID: "client", tokenStore: await tokenStore(), transport: transport)
        let initial = try await client.sync(account: first, now: now)
        let refreshed = try await client.sync(account: first, now: now)
        #expect(initial == refreshed)
        #expect(await transport.calls.map(\.cursor) == [nil, "first-sync", nil])
    }

    @Test
    func pkceBindsCallbackToStateAndRedirect() async throws {
        let client = GoogleCalendarClient(clientID: "client", tokenStore: await tokenStore())
        let redirect = try #require(URL(string: "http://127.0.0.1:41521/oauth"))
        let authorization = client.authorization(redirectURI: redirect)
        let auth = try #require(URLComponents(url: authorization.url, resolvingAgainstBaseURL: false))
        let query = try #require(auth.queryItems)
        let state = try #require(query.first { $0.name == "state" }?.value)
        let challenge = Data(SHA256.hash(data: Data(authorization.verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(query.contains(.init(name: "code_challenge", value: challenge)))
        #expect(query.contains(.init(name: "code_challenge_method", value: "S256")))

        var callback = try #require(URLComponents(url: redirect, resolvingAgainstBaseURL: false))
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "test-code")]
        #expect(try authorization.code(from: try #require(callback.url)) == "test-code")
        callback.port = 41522
        let wrongRedirect = try #require(callback.url)
        #expect(throws: GoogleCalendarError.invalidCallback) { try authorization.code(from: wrongRedirect) }
        callback.port = redirect.port
        callback.queryItems?.append(.init(name: "state", value: "different"))
        let wrongState = try #require(callback.url)
        #expect(throws: GoogleCalendarError.invalidCallback) { try authorization.code(from: wrongState) }
    }

    @Test
    func calendarPromptArmsAndDismissSuppressesSameOccurrence() {
        let event = CalendarEvent(id: "calendar-event", title: "Planning",
                                  startsAt: now.addingTimeInterval(60), endsAt: now.addingTimeInterval(1_800))
        var machine = CaptureStateMachine()
        var coordinator = MeetingTriggerCoordinator()
        let early = coordinator.update(events: [event], callActive: false, machine: &machine,
                                       at: now.addingTimeInterval(-1))
        #expect(early == nil)
        #expect(machine.state == .idle)
        let prompt = coordinator.update(events: [event], callActive: false, machine: &machine, at: now)
        #expect(prompt?.event == event)
        #expect(machine.state == .armed)
        coordinator.dismiss(machine: &machine)
        #expect(machine.state == .idle)
        let duplicate = coordinator.update(events: [event], callActive: true, machine: &machine, at: now)
        #expect(duplicate == nil)
        #expect(machine.state == .idle)
    }

    @Test
    func armedCalendarPromptUsesUpdatedEventAndDismissesAfterReschedule() {
        let event = CalendarEvent(id: "occurrence", title: "Planning", startsAt: now.addingTimeInterval(30),
                                  endsAt: now.addingTimeInterval(120))
        var machine = CaptureStateMachine()
        var coordinator = MeetingTriggerCoordinator()
        #expect(coordinator.update(events: [event], callActive: false, machine: &machine, at: now)?.event == event)

        let updated = CalendarEvent(id: event.id, title: "Review", startsAt: now.addingTimeInterval(40),
                                    endsAt: now.addingTimeInterval(180), attendeeNames: ["Guest"])
        let refreshed = coordinator.update(events: [updated], callActive: false, machine: &machine, at: now)
        #expect(refreshed?.event == updated)
        #expect(refreshed?.expiresAt == updated.endsAt)
        #expect(machine.state == .armed)

        let moved = CalendarEvent(id: event.id, title: updated.title, startsAt: now.addingTimeInterval(240),
                                  endsAt: now.addingTimeInterval(480))
        #expect(coordinator.update(events: [moved], callActive: false, machine: &machine, at: now) == nil)
        #expect(machine.state == .idle)
        #expect(coordinator.update(events: [moved], callActive: false, machine: &machine,
                                   at: moved.startsAt.addingTimeInterval(-60))?.event == moved)
    }

    @Test
    func audioActivityCanArmAgainAfterCallEndsAndApprovalStartsCapture() {
        var machine = CaptureStateMachine()
        var coordinator = MeetingTriggerCoordinator()
        let call = coordinator.update(events: [], callActive: true, machine: &machine, at: now)
        #expect(call != nil)
        #expect(call?.event == nil)
        coordinator.dismiss(machine: &machine)
        #expect(machine.state == .idle)
        let sameCall = coordinator.update(events: [], callActive: true, machine: &machine, at: now)
        #expect(sameCall == nil)
        coordinator.update(events: [], callActive: false, machine: &machine, at: now)
        coordinator.update(events: [], callActive: true, machine: &machine, at: now)
        #expect(machine.state == .armed)
        coordinator.approve(.tap, machine: &machine)
        #expect(machine.state == .recordingTap)
        #expect(coordinator.prompt == nil)
    }

    private func eventJSON(id: String, uid: String, at offset: TimeInterval, title: String) -> String {
        let formatter = ISO8601DateFormatter()
        let start = formatter.string(from: now.addingTimeInterval(offset))
        let end = formatter.string(from: now.addingTimeInterval(offset + 900))
        return """
        {"id":"\(id)","iCalUID":"\(uid)","summary":"\(title)",
          "start":{"dateTime":"\(start)"},"end":{"dateTime":"\(end)"}}
        """
    }

    @Test
    func overlappingOccurrencesPromptAfterDismissalAndApproval() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let earlier = CalendarEvent(id: "first", title: "First", startsAt: now.addingTimeInterval(-30),
                                    endsAt: now.addingTimeInterval(300))
        let later = CalendarEvent(id: "second", title: "Second", startsAt: now.addingTimeInterval(30),
                                  endsAt: now.addingTimeInterval(600))
        let events = [later, earlier]
        var coordinator = MeetingTriggerCoordinator()
        var machine = CaptureStateMachine()
        #expect(coordinator.update(events: events, callActive: true, machine: &machine, at: now)?.event == earlier)
        coordinator.dismiss(machine: &machine)
        #expect(coordinator.update(events: events, callActive: true, machine: &machine, at: now)?.event == later)
        coordinator.approve(.tap, machine: &machine)
        let stopped = machine.handle(.stop, at: now)
        #expect(stopped)
        let finished = machine.handle(.finished(.final), at: now)
        #expect(finished)
        let backToBack = CalendarEvent(id: "third", title: "Third", startsAt: now.addingTimeInterval(300),
                                       endsAt: now.addingTimeInterval(900))
        #expect(coordinator.update(events: events + [backToBack], callActive: true, machine: &machine,
                                   at: now.addingTimeInterval(260))?.event == backToBack)
    }

}
