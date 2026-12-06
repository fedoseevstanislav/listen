import EventKit
import Foundation
import ListenCore
import Observation

@MainActor @Observable
final class CalendarController {
    private let settings: AppSettings
    private let apple = EventKitCalendarReader()
    @ObservationIgnored private var google: GoogleCalendarClient?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var appleChanges: Task<Void, Never>?
    @ObservationIgnored private var googleEvents: [CalendarEvent] = []
    @ObservationIgnored private var onChange: (@MainActor () -> Void)?
    private(set) var events: [CalendarEvent] = []
    private(set) var busy = false
    private(set) var refreshing = false
    var error: String?

    init(settings: AppSettings) { self.settings = settings }

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        if settings.appleCalendar { watchApple() }
        restartPolling()
    }

    func connect(label: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let client = try googleClient()
            let (callback, authorization) = try await GoogleCalendarSignIn().authorize(with: client)
            let account = try await client.connect(label: label, callback: callback, authorization: authorization)
            settings.googleAccounts.removeAll { $0.id == account.id }
            settings.googleAccounts.append(account)
            restartPolling()
        } catch {
            self.error = "Google Calendar could not be connected. Check the Desktop OAuth client and try again."
        }
    }

    func disconnect(_ account: CalendarAccount) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let client = try googleClient()
            try await client.disconnect(account)
            settings.googleAccounts.removeAll { $0.id == account.id }
            googleEvents = await client.cachedEvents(for: settings.googleAccounts)
            publish()
            restartPolling()
        } catch {
            self.error = "The account could not be removed from Keychain."
        }
    }

    func resetGoogleClient() { google = nil }

    func setAppleEnabled(_ enabled: Bool) async {
        error = nil
        if enabled {
            do {
                guard try await apple.requestAccess() else {
                    error = "Allow calendar access in System Settings to see Apple Calendar events."
                    return
                }
            } catch {
                self.error = "Apple Calendar access could not be requested."
                return
            }
        }
        settings.appleCalendar = enabled
        watchApple()
        publish()
    }

    private func watchApple() {
        appleChanges?.cancel()
        guard settings.appleCalendar else { return }
        appleChanges = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .EKEventStoreChanged).map({ _ in () }) {
                self?.publish()
            }
        }
    }

    private func googleClient() throws -> GoogleCalendarClient {
        let clientID = settings.googleClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { throw GoogleCalendarError.missingCredentials }
        if let google { return google }
        let client = try GoogleCalendarClient(clientID: clientID,
                                              clientSecret: settings.secret("google-client-secret") ?? "",
                                              tokenStore: MacKeychainTokenStore())
        google = client
        return client
    }

    private func restartPolling() {
        refreshTask?.cancel()
        guard !settings.googleAccounts.isEmpty else {
            googleEvents = []
            publish()
            return
        }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
            }
        }
    }

    func refresh() async {
        guard !refreshing, !settings.googleAccounts.isEmpty else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let client = try googleClient()
            var failed = false
            await withTaskGroup(of: Bool.self) { group in
                for account in settings.googleAccounts {
                    group.addTask { (try? await client.sync(account: account)) != nil }
                }
                for await success in group where !success { failed = true }
            }
            googleEvents = await client.cachedEvents(for: settings.googleAccounts)
            if !Task.isCancelled {
                error = failed ? "Some Google calendars could not be refreshed." : nil
            }
        } catch {
            self.error = "Check the Google Calendar connection settings."
        }
        publish()
    }

    private func publish() {
        let now = Date()
        let native = settings.appleCalendar ? apple.events(from: now, to: now.addingTimeInterval(14 * 86_400)) : []
        events = CalendarEvent.merge(googleEvents + native).filter { $0.endsAt > now }
        onChange?()
    }
}
