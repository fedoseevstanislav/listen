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
    func googleCalendarUsesNamesOrEmailFallbackAndOmitsNonAttendees() async throws {
        let item = eventJSON(id: "event", uid: "event", at: 120, title: "Planning")
        let attendees = #"""
        ,"attendees":[
            {"displayName":"  Guest  ","email":"unused@example.invalid","self":false},
            {"displayName":"Optional Guest"},
            {"email":"sample.guest+work@example.invalid"},
            {"displayName":"   ","email":"observer@example.invalid","resource":false},
            {"email":"owner@example.invalid","self":true},
            {"displayName":"Meeting Room","email":"room@example.invalid","resource":true},
            {"email":"room@resource.calendar.google.com"},
            {"email":"noreply@example.invalid"}
        ]}
        """#
        let transport = Transport(items: ["first": String(item.dropLast()) + attendees])
        let client = GoogleCalendarClient(clientID: "client", tokenStore: await tokenStore(), transport: transport)
        let events = try await client.sync(account: first, now: now)
        #expect(events.map(\.attendeeNames) == [["Guest", "Optional Guest", "Sample Guest", "Observer"]])
    }

    @Test
    func attendeeFallbackSplitsLocalPartAndDropsTokensWithoutLetters() {
        let email = "  sample--42_GUEST7+work@example.invalid\n"
        #expect(GoogleCalendarClient.attendeeDisplayName(displayName: nil, email: email) == "Sample Guest7")
    }

    @Test(arguments: [
        "noreply", "no-reply", "calendar", "notifications", "mailer-daemon", "invitations",
        "info", "hello", "support", "admin", "team", "meetings",
    ])
    func attendeeFallbackSkipsGenericAddresses(localPart: String) {
        let email = "\(localPart.uppercased())+tag@example.invalid"
        #expect(GoogleCalendarClient.attendeeDisplayName(displayName: nil, email: email) == nil)
    }

    @Test(arguments: [
        nil, "", "  ", "invalid", "@example.invalid", "sample@", "sample@@example.invalid",
        "123_456@example.invalid", "room@CALENDAR.GOOGLE.COM", "room@resource.calendar.google.com",
    ] as [String?])
    func attendeeFallbackSkipsUnusableAddresses(email: String?) {
        #expect(GoogleCalendarClient.attendeeDisplayName(displayName: nil, email: email) == nil)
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

    @Test
    func callOnlyPromptRemainsArmedUntilTheCallEnds() {
        var coordinator = MeetingTriggerCoordinator()
        var machine = CaptureStateMachine()
        let prompt = coordinator.update(events: [], callActive: true, machine: &machine, at: now)
        #expect(prompt != nil)
        #expect(prompt?.event == nil)
        #expect(coordinator.update(events: [], callActive: true, machine: &machine,
                                   at: now.addingTimeInterval(120)) == prompt)
        #expect(machine.state == .armed)
        #expect(coordinator.update(events: [], callActive: false, machine: &machine,
                                   at: now.addingTimeInterval(121)) == nil)
        #expect(machine.state == .idle)
        #expect(coordinator.update(events: [], callActive: true, machine: &machine,
                                   at: now.addingTimeInterval(122)) != nil)
    }

    @Test(arguments: [false, true])
    func stoppingAnApprovedCallDoesNotRearmTheCallOrItsCalendarEvent(withCalendarEvent: Bool) {
        let event = CalendarEvent(id: "call-event", title: "Planning", startsAt: now,
                                  endsAt: now.addingTimeInterval(1_800))
        let events = withCalendarEvent ? [event] : []
        var coordinator = MeetingTriggerCoordinator()
        var machine = CaptureStateMachine()
        let prompt = coordinator.update(events: events, callActive: true, machine: &machine, at: now)
        #expect(prompt != nil)
        #expect(prompt?.event == events.first)
        coordinator.approve(.tap, machine: &machine)
        #expect(machine.state == .recordingTap)
        #expect(coordinator.prompt == nil)

        let stoppedAt = now.addingTimeInterval(30)
        let stopped = machine.handle(.stop, at: stoppedAt)
        #expect(stopped)
        let finished = machine.handle(.finished(.final), at: stoppedAt)
        #expect(finished)
        #expect(coordinator.update(events: events, callActive: true, machine: &machine, at: stoppedAt) == nil)
        #expect(coordinator.handledCall)
        #expect(machine.state == .idle)
        #expect(coordinator.update(events: events, callActive: false, machine: &machine,
                                   at: stoppedAt.addingTimeInterval(1)) == nil)
        let nextCall = coordinator.update(events: events, callActive: true, machine: &machine,
                                          at: stoppedAt.addingTimeInterval(2))
        #expect(nextCall != nil)
        #expect(nextCall?.event == nil)
        #expect(!coordinator.handledCall)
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

    @Test
    func differentCalendarPromptDoesNotMakeTheHandledCallEligibleAgain() {
        let first = CalendarEvent(id: "first-call-event", title: "Planning", startsAt: now,
                                  endsAt: now.addingTimeInterval(900))
        let second = CalendarEvent(id: "next-call-event", title: "Review", startsAt: now.addingTimeInterval(30),
                                   endsAt: now.addingTimeInterval(900))
        var coordinator = MeetingTriggerCoordinator()
        var machine = CaptureStateMachine()
        #expect(coordinator.update(events: [first, second], callActive: true, machine: &machine,
                                   at: now)?.event == first)
        coordinator.approve(.tap, machine: &machine)
        let stopped = machine.handle(.stop)
        #expect(stopped)
        let finished = machine.handle(.finished(.final))
        #expect(finished)
        #expect(coordinator.update(events: [first, second], callActive: true, machine: &machine,
                                   at: now.addingTimeInterval(10))?.event == second)
        #expect(coordinator.handledCall)
    }

    @Test
    func catalogMatchesNativeCallAppsCaseInsensitively() {
        let apps = [
            ("US.ZOOM.XOS", "Zoom"),
            ("us.zoom.aomhost", "Zoom"),
            ("us.zoom.cpthost", "Zoom"),
            ("com.microsoft.teams2", "Microsoft Teams"),
            ("com.microsoft.teams", "Microsoft Teams"),
            ("com.apple.FaceTime", "FaceTime"),
            ("cisco-systems.spark", "Webex"),
            ("com.cisco.webexmeetingsapp", "Webex"),
            ("com.cisco.webex.meetings", "Webex"),
            ("com.tinyspeck.slackmacgap", "Slack"),
            ("com.hnc.discord", "Discord"),
            ("ru.keepcoder.telegram", "Telegram"),
            ("net.whatsapp.whatsapp", "WhatsApp"),
            ("com.loom.desktop", "Loom"),
            ("com.skype.skype", "Skype"),
            ("ru.yandex.desktop.Telemost", "Yandex Telemost"),
        ]
        for (bundleID, appName) in apps {
            #expect(ConferenceCallCatalog.match(bundleID: bundleID)
                    == ActiveConferenceCall(appName: appName, bundleID: bundleID))
        }
    }

    @Test
    func catalogMatchesBrowserTitlesCaseInsensitively() {
        let browserWindows = [
            ("com.google.Chrome", "Google MEET", "Google Meet"),
            ("com.apple.safari", "meet.google.com", "Google Meet"),
            ("company.thebrowser.browser", "Meet - abc-defg-hij", "Google Meet"),
            ("com.brave.browser", "Meet – abc-defg-hij", "Google Meet"),
            ("com.apple.Safari", "Zoom Meeting", "Zoom"),
            ("org.mozilla.firefox", "Zoom Webinar", "Zoom"),
            ("com.microsoft.edgemac", "Zoom Workplace", "Zoom"),
            ("com.operasoftware.opera", "Weekly sync | Microsoft Teams", "Microsoft Teams"),
            ("com.vivaldi.vivaldi", "Engineering Huddle", "Slack"),
            ("ai.perplexity.comet", "Engineering | Slack", "Slack"),
            ("com.openai.atlas", "Whereby", "Whereby"),
            ("com.google.chrome", "Studio | Riverside", "Riverside"),
        ]
        for (bundleID, title, appName) in browserWindows {
            #expect(ConferenceCallCatalog.match(bundleID: bundleID, windowTitles: ["Other window", title])
                    == ActiveConferenceCall(appName: appName, bundleID: bundleID))
        }
    }

    @Test
    func catalogMatchesTelemostAcrossBrowsersAndTitleFormats() {
        let browsers = ["com.google.Chrome", "ru.yandex.desktop.yandex-browser", "company.thebrowser.dia"]
        let titles = ["Яндекс Телемост", "telemost.yandex.ru", "Yandex Telemost"]
        for bundleID in browsers {
            for title in titles {
                #expect(ConferenceCallCatalog.match(bundleID: bundleID, windowTitles: [title])
                        == ActiveConferenceCall(appName: "Yandex Telemost", bundleID: bundleID))
            }
        }
    }

    @Test
    func browserInputHasAGenericFallbackAndOtherMicrophoneUsersAreExcluded() {
        let chrome = "com.google.chrome"
        let genericCall = ActiveConferenceCall(appName: "Browser Call", bundleID: chrome)
        #expect(ConferenceCallCatalog.match(bundleID: chrome) == genericCall)
        #expect(ConferenceCallCatalog.match(bundleID: chrome, windowTitles: ["Microphone test"]) == genericCall)
        for bundleID in ["com.apple.VoiceMemos", "com.apple.QuickTimePlayerX", "com.apple.Siri", "org.example.daw"] {
            #expect(ConferenceCallCatalog.match(bundleID: bundleID, windowTitles: ["Zoom Meeting"]) == nil)
        }
    }

    @Test
    func browserHelperCanBeAttributedOnlyToAnAllowlistedBrowser() {
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "com.google.Chrome.helper") == "com.google.Chrome")
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "com.brave.browser.HELPER.renderer")
                == "com.brave.browser")
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "ru.yandex.desktop.yandex-browser.helper")
                == "ru.yandex.desktop.yandex-browser")
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "company.thebrowser.dia.helper")
                == "company.thebrowser.dia")
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "com.google.chrome.helperish") == nil)
        #expect(ConferenceCallCatalog.browserBundleID(forHelper: "org.example.app.helper") == nil)
        #expect(ConferenceCallCatalog.match(bundleID: "com.google.Chrome.helper") == nil)
    }

    @Test
    func zoomWindowFallbackRequiresAMeetingOrWebinarInTheMainApp() {
        let zoom = ActiveConferenceCall(appName: "Zoom", bundleID: "US.ZOOM.XOS")
        for title in ["Zoom Meeting", "Team Sync — ZOOM WEBINAR"] {
            #expect(ConferenceCallCatalog.matchActiveMeetingWindow(bundleID: zoom.bundleID, windowTitle: title) == zoom)
        }
        #expect(ConferenceCallCatalog.matchActiveMeetingWindow(bundleID: zoom.bundleID, windowTitle: "Zoom Workplace")
                == nil)
        #expect(ConferenceCallCatalog.matchActiveMeetingWindow(bundleID: "us.zoom.cpthost", windowTitle: "Zoom Meeting")
                == nil)
        #expect(ConferenceCallCatalog.matchActiveMeetingWindow(bundleID: "com.apple.safari", windowTitle: "Zoom Meeting")
                == nil)
    }

    private let zoomCall = ActiveConferenceCall(appName: "Zoom", bundleID: "us.zoom.xos")
    private let browserCall = ActiveConferenceCall(appName: "Browser Call", bundleID: "com.google.chrome")

    @Test
    func offlineRecordingNeverArmsEvenWithGenericBrowserInput() {
        var monitor = CallEndMonitor()
        #expect(monitor.update(activeCall: nil, at: now) == .none)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(30)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(60)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(3_600)) == .none)
        #expect(monitor.observedCallApp == nil)
    }

    @Test
    func sustainedGenericBrowserCallArmsGraceAndCountdown() {
        var monitor = CallEndMonitor()
        #expect(monitor.genericCallArmDuration == 15)
        #expect(monitor.update(activeCall: browserCall, at: now) == .none)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(14.99)) == .none)
        #expect(monitor.observedCallApp == nil)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(15)) == .none)
        #expect(monitor.observedCallApp == "Browser Call")

        let firstAbsence = now.addingTimeInterval(16)
        #expect(monitor.update(activeCall: nil, at: firstAbsence) == .none)
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(9.99)) == .none)
        for offset in 10..<20 {
            #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(Double(offset)))
                    == .countdown(appName: "Browser Call", secondsRemaining: 20 - offset))
        }
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(20))
                == .shouldStop(appName: "Browser Call"))
    }

    @Test
    func interruptedGenericBrowserInputDoesNotAccumulateArmTime() {
        var monitor = CallEndMonitor()
        #expect(monitor.update(activeCall: browserCall, at: now) == .none)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(10)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(11)) == .none)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(12)) == .none)
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(22)) == .none)
        #expect(monitor.observedCallApp == nil)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(23)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(60)) == .none)
    }

    @Test
    func suspendedObservationClearsUnconfirmedBrowserInput() {
        var monitor = CallEndMonitor()
        _ = monitor.update(activeCall: browserCall, at: now)
        monitor.suspendObservation()
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(60)) == .none)
        #expect(monitor.observedCallApp == nil)
        _ = monitor.update(activeCall: browserCall, at: now.addingTimeInterval(75))
        #expect(monitor.observedCallApp == "Browser Call")
    }

    @Test
    func observedCallGetsTenSecondsOfGraceAndTenSecondsOfCountdown() {
        var monitor = CallEndMonitor()
        let firstAbsence = now.addingTimeInterval(1)
        #expect(monitor.update(activeCall: zoomCall, at: now) == .none)
        #expect(monitor.observedCallApp == "Zoom")
        #expect(monitor.update(activeCall: nil, at: firstAbsence) == .none)
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(9.99)) == .none)
        for offset in 10..<20 {
            #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(Double(offset)))
                    == .countdown(appName: "Zoom", secondsRemaining: 20 - offset))
        }
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(19.99))
                == .countdown(appName: "Zoom", secondsRemaining: 1))
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(20))
                == .shouldStop(appName: "Zoom"))
    }

    @Test
    func nativeTelemostArmsCallEndMonitorImmediately() throws {
        let bundleID = "ru.yandex.desktop.telemost"
        let call = try #require(ConferenceCallCatalog.match(bundleID: bundleID))
        var monitor = CallEndMonitor()
        #expect(monitor.update(activeCall: call, at: now) == .none)
        #expect(monitor.observedCallApp == "Yandex Telemost")

        let firstAbsence = now.addingTimeInterval(1)
        #expect(monitor.update(activeCall: nil, at: firstAbsence) == .none)
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(9.99)) == .none)
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(10))
                == .countdown(appName: "Yandex Telemost", secondsRemaining: 10))
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(19.99))
                == .countdown(appName: "Yandex Telemost", secondsRemaining: 1))
        #expect(monitor.update(activeCall: nil, at: firstAbsence.addingTimeInterval(20))
                == .shouldStop(appName: "Yandex Telemost"))
    }

    @Test
    func resumedCallCancelsGraceAndCountdown() {
        var monitor = CallEndMonitor()
        #expect(monitor.update(activeCall: nil, at: now) == .none)
        #expect(monitor.update(activeCall: zoomCall, at: now.addingTimeInterval(1)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(2)) == .none)
        #expect(monitor.update(activeCall: zoomCall, at: now.addingTimeInterval(11)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(12)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(13)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(22))
                == .countdown(appName: "Zoom", secondsRemaining: 10))
        #expect(monitor.update(activeCall: zoomCall, at: now.addingTimeInterval(31)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(32)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(42))
                == .countdown(appName: "Zoom", secondsRemaining: 10))
    }

    @Test
    func genericBrowserInputCancelsPendingEndWithoutReplacingTheIdentifiedCall() {
        var monitor = CallEndMonitor()
        _ = monitor.update(activeCall: zoomCall, at: now)
        _ = monitor.update(activeCall: nil, at: now.addingTimeInterval(1))
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(11))
                == .countdown(appName: "Zoom", secondsRemaining: 10))
        #expect(monitor.update(activeCall: browserCall, at: now.addingTimeInterval(21)) == .none)
        #expect(monitor.observedCallApp == "Zoom")
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(22)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(32))
                == .countdown(appName: "Zoom", secondsRemaining: 10))
    }

    @Test
    func clearingAPendingEndPreservesObservationAndRestartsGrace() {
        var monitor = CallEndMonitor(graceDuration: 3, countdownDuration: 2)
        _ = monitor.update(activeCall: zoomCall, at: now)
        _ = monitor.update(activeCall: nil, at: now.addingTimeInterval(1))
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(4))
                == .countdown(appName: "Zoom", secondsRemaining: 2))
        monitor.cancelPendingEnd()
        #expect(monitor.observedCallApp == "Zoom")
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(60)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(63))
                == .countdown(appName: "Zoom", secondsRemaining: 2))
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(65)) == .shouldStop(appName: "Zoom"))
    }

    @Test
    func keepRecordingSuppressesLaterStopsAndResetClearsTheRecordingState() {
        var monitor = CallEndMonitor()
        _ = monitor.update(activeCall: zoomCall, at: now)
        _ = monitor.update(activeCall: nil, at: now.addingTimeInterval(1))
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(11))
                == .countdown(appName: "Zoom", secondsRemaining: 10))
        monitor.suppressForCurrentRecording()
        #expect(monitor.suppressed)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(30)) == .none)
        let teams = ActiveConferenceCall(appName: "Microsoft Teams", bundleID: "com.microsoft.teams2")
        #expect(monitor.update(activeCall: teams, at: now.addingTimeInterval(31)) == .none)
        #expect(monitor.observedCallApp == "Microsoft Teams")
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(32)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(60)) == .none)
        monitor.reset()
        #expect(monitor == CallEndMonitor())
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(90)) == .none)
        #expect(monitor.update(activeCall: nil, at: now.addingTimeInterval(120)) == .none)
    }

    @Test
    func isAwaitingEndTracksGraceAndCountdownOnly() {
        var monitor = CallEndMonitor(graceDuration: 5, countdownDuration: 5)
        #expect(!monitor.isAwaitingEnd)
        _ = monitor.update(activeCall: zoomCall, at: now)
        #expect(!monitor.isAwaitingEnd)
        _ = monitor.update(activeCall: nil, at: now.addingTimeInterval(1))
        #expect(monitor.isAwaitingEnd)
        _ = monitor.update(activeCall: zoomCall, at: now.addingTimeInterval(2))
        #expect(!monitor.isAwaitingEnd)
        _ = monitor.update(activeCall: nil, at: now.addingTimeInterval(3))
        #expect(monitor.isAwaitingEnd)
        monitor.suppressForCurrentRecording()
        #expect(!monitor.isAwaitingEnd)
    }
}
