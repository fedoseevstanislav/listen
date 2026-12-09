import CryptoKit
import Foundation

public struct CalendarAccount: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct CalendarEvent: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let startsAt: Date
    public let endsAt: Date
    public let isAllDay: Bool
    public let meetingURL: URL?
    public let attendeeNames: [String]

    public init(id: String, title: String, startsAt: Date, endsAt: Date, isAllDay: Bool = false,
                meetingURL: URL? = nil, attendeeNames: [String] = []) {
        self.id = id
        self.title = title
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.isAllDay = isAllDay
        self.meetingURL = meetingURL
        self.attendeeNames = attendeeNames
    }

    public static func occurrenceID(uid: String, start: Date) -> String {
        "\(uid)#\(Int64(start.timeIntervalSince1970))"
    }

    public static func merge(_ events: [CalendarEvent]) -> [CalendarEvent] {
        var byID: [String: CalendarEvent] = [:]
        for event in events {
            guard let existing = byID[event.id] else {
                byID[event.id] = event
                continue
            }
            let preferred = existing.meetingURL != nil || event.meetingURL == nil ? existing : event
            byID[event.id] = CalendarEvent(id: preferred.id, title: preferred.title, startsAt: preferred.startsAt,
                                         endsAt: preferred.endsAt, isAllDay: preferred.isAllDay,
                                         meetingURL: preferred.meetingURL,
                                         attendeeNames: Array(Set(existing.attendeeNames + event.attendeeNames)).sorted())
        }
        return byID.values.sorted {
            $0.startsAt == $1.startsAt ? $0.id < $1.id : $0.startsAt < $1.startsAt
        }
    }
}

public enum GoogleCalendarError: Error, Equatable, Sendable {
    case invalidCallback, accessDenied, missingCredentials, invalidResponse, httpStatus(Int)
}

public struct GoogleCalendarAuthorization: Sendable {
    public let url: URL
    public let redirectURI: URL
    private let state: String
    let verifier: String

    init(clientID: String, redirectURI: URL) {
        let verifier = Self.nonce()
        let state = Self.nonce()
        self.verifier = verifier
        self.state = state
        self.redirectURI = redirectURI
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI.absoluteString),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "openid https://www.googleapis.com/auth/calendar.events.readonly"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "select_account consent"),
        ]
        url = components.url!
    }

    public func code(from callback: URL) throws -> String {
        let components = URLComponents(url: callback, resolvingAgainstBaseURL: false)
        guard callback.scheme == redirectURI.scheme, callback.host == redirectURI.host,
              callback.port == redirectURI.port, callback.path == redirectURI.path,
              let items = components?.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state] else {
            throw GoogleCalendarError.invalidCallback
        }
        if items.contains(where: { $0.name == "error" }) { throw GoogleCalendarError.accessDenied }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else {
            throw GoogleCalendarError.invalidCallback
        }
        return code
    }

    private static func nonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

public actor GoogleCalendarClient {
    private static let genericAttendeeLocalParts: Set<String> = [
        "noreply", "no-reply", "calendar", "notifications", "mailer-daemon", "invitations",
        "info", "hello", "support", "admin", "team", "meetings",
    ]

    static func attendeeDisplayName(displayName: String?, email: String?) -> String? {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        guard let address = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.contains(where: \.isWhitespace) else { return nil }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty,
              !parts[1].lowercased().hasSuffix("calendar.google.com") else { return nil }

        let localPart = parts[0].prefix { $0 != "+" }
        guard !genericAttendeeLocalParts.contains(localPart.lowercased()) else { return nil }
        let name = localPart.split { $0 == "." || $0 == "_" || $0 == "-" }
            .filter { $0.contains(where: \.isLetter) }
            .map { String($0).capitalized }
            .joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    private struct Cache: Sendable {
        let startedAt: Date
        var token: String?
        var events: [String: CalendarEvent] = [:]
    }

    private let clientID: String
    private let clientSecret: String
    private let tokenStore: any KeychainTokenStore
    private let transport: any HTTPTransport
    private var caches: [String: Cache] = [:]
    private var requests: [String: Task<[CalendarEvent], any Error>] = [:]

    public init(clientID: String, clientSecret: String = "", tokenStore: any KeychainTokenStore,
                transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.tokenStore = tokenStore
        self.transport = transport
    }

    public nonisolated func authorization(redirectURI: URL) -> GoogleCalendarAuthorization {
        GoogleCalendarAuthorization(clientID: clientID, redirectURI: redirectURI)
    }

    public func connect(label: String, callback: URL, authorization: GoogleCalendarAuthorization,
                        now: Date = Date()) async throws -> CalendarAccount {
        let code = try authorization.code(from: callback)
        let reply = try await tokenRequest([
            "code": code, "code_verifier": authorization.verifier,
            "redirect_uri": authorization.redirectURI.absoluteString, "grant_type": "authorization_code",
        ])
        let identityURL = URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!
        let data = try await send(authorizedRequest(identityURL, accessToken: reply.access_token))
        let identity = try JSONDecoder().decode(Identity.self, from: data)
        guard !identity.sub.isEmpty else { throw GoogleCalendarError.invalidResponse }
        await finishPendingSync(accountID: identity.sub)
        let existing = try await tokenStore.load(accountID: identity.sub)
        let tokens = try reply.tokens(previousRefreshToken: existing?.refreshToken, now: now)
        try await tokenStore.save(tokens, accountID: identity.sub)
        caches.removeValue(forKey: identity.sub)
        return CalendarAccount(id: identity.sub, label: label)
    }

    public func disconnect(_ account: CalendarAccount) async throws {
        await finishPendingSync(accountID: account.id)
        try await tokenStore.remove(accountID: account.id)
        caches.removeValue(forKey: account.id)
    }

    private func finishPendingSync(accountID: String) async {
        guard let request = requests[accountID] else { return }
        request.cancel()
        _ = await request.result
    }

    public func cachedEvents(for accounts: [CalendarAccount]) -> [CalendarEvent] {
        CalendarEvent.merge(accounts.flatMap { account in
            caches[account.id].map { Array($0.events.values) } ?? []
        })
    }

    public func sync(accounts: [CalendarAccount], now: Date = Date()) async throws -> [CalendarEvent] {
        try await withThrowingTaskGroup(of: [CalendarEvent].self) { group in
            for account in accounts {
                group.addTask { try await self.sync(account: account, now: now) }
            }
            for try await _ in group {}
        }
        return cachedEvents(for: accounts)
    }

    public func sync(account: CalendarAccount, now: Date = Date()) async throws -> [CalendarEvent] {
        if let request = requests[account.id] { return try await request.value }
        let request = Task { try await synchronize(account: account, now: now) }
        requests[account.id] = request
        defer { requests.removeValue(forKey: account.id) }
        return try await request.value
    }

    private func synchronize(account: CalendarAccount, now: Date) async throws -> [CalendarEvent] {
        guard var tokens = try await tokenStore.load(accountID: account.id) else {
            throw GoogleCalendarError.missingCredentials
        }
        let hasRefreshed = tokens.expiresAt.timeIntervalSince(now) <= 60
        if hasRefreshed { tokens = try await refresh(tokens, for: account, now: now) }
        let full = Cache(startedAt: now)
        let previous = caches[account.id].flatMap { now.timeIntervalSince($0.startedAt) < 86_400 ? $0 : nil }
        let next: Cache
        do {
            next = try await syncFreshCursor(previous ?? full, full: full, accessToken: tokens.accessToken)
        } catch GoogleCalendarError.httpStatus(401) where !hasRefreshed {
            tokens = try await refresh(tokens, for: account, now: now)
            next = try await syncFreshCursor(previous ?? full, full: full, accessToken: tokens.accessToken)
        }
        try Task.checkCancellation()
        caches[account.id] = next
        return CalendarEvent.merge(Array(next.events.values))
    }

    private func syncFreshCursor(_ cache: Cache, full: Cache, accessToken: String) async throws -> Cache {
        do {
            return try await pages(cache, accessToken: accessToken)
        } catch GoogleCalendarError.httpStatus(410) where cache.token != nil {
            return try await pages(full, accessToken: accessToken)
        }
    }

    private func pages(_ initial: Cache, accessToken: String) async throws -> Cache {
        var cache = initial
        var pageToken: String?
        var visited = Set<String>()
        repeat {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/primary/events")!
            var query = [
                URLQueryItem(name: "singleEvents", value: "true"),
                URLQueryItem(name: "showDeleted", value: "true"),
                URLQueryItem(name: "maxResults", value: "250"),
            ]
            if let token = initial.token {
                query.append(.init(name: "syncToken", value: token))
            } else {
                let formatter = ISO8601DateFormatter()
                query.append(.init(name: "timeMin", value: formatter.string(from: initial.startedAt)))
                let end = initial.startedAt.addingTimeInterval(14 * 86_400)
                query.append(.init(name: "timeMax", value: formatter.string(from: end)))
            }
            if let pageToken { query.append(.init(name: "pageToken", value: pageToken)) }
            url.queryItems = query
            let data = try await send(authorizedRequest(url.url!, accessToken: accessToken))
            let page = try JSONDecoder().decode(EventPage.self, from: data)
            for item in page.items ?? [] {
                cache.events[item.id] = item.event(timeZone: page.timeZone)
            }
            pageToken = page.nextPageToken
            if let pageToken {
                guard visited.insert(pageToken).inserted else { throw GoogleCalendarError.invalidResponse }
            } else {
                guard let token = page.nextSyncToken, !token.isEmpty else {
                    throw GoogleCalendarError.invalidResponse
                }
                cache.token = token
            }
        } while pageToken != nil
        return cache
    }

    private func refresh(_ tokens: CalendarTokens, for account: CalendarAccount, now: Date) async throws
        -> CalendarTokens {
        let reply = try await tokenRequest(["refresh_token": tokens.refreshToken, "grant_type": "refresh_token"])
        let refreshed = try reply.tokens(previousRefreshToken: tokens.refreshToken, now: now)
        try Task.checkCancellation()
        try await tokenStore.save(refreshed, accountID: account.id)
        return refreshed
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenReply {
        var fields = fields
        fields["client_id"] = clientID
        if !clientSecret.isEmpty { fields["client_secret"] = clientSecret }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let form = fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }.joined(separator: "&")
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        let data = try await send(request)
        return try JSONDecoder().decode(TokenReply.self, from: data)
    }

    private func authorizedRequest(_ url: URL, accessToken: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.send(request, uploadingFile: nil)
        guard (200..<300).contains(response.statusCode) else {
            throw GoogleCalendarError.httpStatus(response.statusCode)
        }
        return data
    }

    private struct Identity: Decodable { let sub: String }

    private struct TokenReply: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: TimeInterval

        func tokens(previousRefreshToken: String?, now: Date) throws -> CalendarTokens {
            guard !access_token.isEmpty, expires_in > 0,
                  let refresh = refresh_token ?? previousRefreshToken, !refresh.isEmpty else {
                throw GoogleCalendarError.missingCredentials
            }
            return CalendarTokens(accessToken: access_token, refreshToken: refresh,
                                  expiresAt: now.addingTimeInterval(expires_in))
        }
    }

    private struct EventPage: Decodable {
        let items: [GoogleEvent]?
        let timeZone: String?
        let nextPageToken: String?
        let nextSyncToken: String?
    }

    private struct GoogleEvent: Decodable {
        struct DateValue: Decodable {
            let date: String?
            let dateTime: String?
            let timeZone: String?

            func value(defaultZone: String?) -> Date? {
                if let dateTime {
                    let formatter = ISO8601DateFormatter()
                    if let time = formatter.date(from: dateTime) { return time }
                    formatter.formatOptions.insert(.withFractionalSeconds)
                    return formatter.date(from: dateTime)
                }
                guard let date else { return nil }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: timeZone ?? defaultZone ?? "UTC")
                formatter.dateFormat = "yyyy-MM-dd"
                return formatter.date(from: date)
            }
        }

        let id: String
        let iCalUID: String?
        let summary: String?
        let status: String?
        let start: DateValue?
        let end: DateValue?
        let originalStartTime: DateValue?
        struct Attendee: Decodable {
            let displayName: String?
            let email: String?
            let isSelf: Bool?
            let resource: Bool?

            enum CodingKeys: String, CodingKey {
                case displayName, email, resource
                case isSelf = "self"
            }
        }
        let hangoutLink: URL?
        let attendees: [Attendee]?

        func event(timeZone: String?) -> CalendarEvent? {
            guard status != "cancelled", let start, let startsAt = start.value(defaultZone: timeZone),
                  let endsAt = end?.value(defaultZone: timeZone), endsAt > startsAt else { return nil }
            let occurrence = originalStartTime?.value(defaultZone: timeZone) ?? startsAt
            let attendeeNames = attendees?.compactMap { attendee -> String? in
                guard attendee.isSelf != true, attendee.resource != true else { return nil }
                return GoogleCalendarClient.attendeeDisplayName(displayName: attendee.displayName, email: attendee.email)
            } ?? []
            return CalendarEvent(id: CalendarEvent.occurrenceID(uid: iCalUID ?? id, start: occurrence),
                                 title: summary ?? "Calendar event", startsAt: startsAt, endsAt: endsAt,
                                 isAllDay: start.date != nil, meetingURL: hangoutLink,
                                 attendeeNames: attendeeNames)
        }
    }
}
