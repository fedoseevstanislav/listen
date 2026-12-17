import Foundation
import LocalAuthentication
import Security

public struct CalendarTokens: Codable, Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

public protocol KeychainTokenStore: Sendable {
    func load(accountID: String) async throws -> CalendarTokens?
    func save(_ tokens: CalendarTokens, accountID: String) async throws
    func remove(accountID: String) async throws
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus
}

public struct MacKeychainTokenStore: KeychainTokenStore {
    private let keychain = KeychainCredentials(service: "org.listen.app.google-calendar")

    public init() {}

    public func load(accountID: String) async throws -> CalendarTokens? {
        guard let data = try keychain.load(account: accountID) else { return nil }
        return try JSONDecoder().decode(CalendarTokens.self, from: data)
    }

    public func save(_ tokens: CalendarTokens, accountID: String) async throws {
        try keychain.save(JSONEncoder().encode(tokens), account: accountID)
    }

    public func remove(accountID: String) async throws {
        try keychain.remove(account: accountID)
    }
}

public actor InMemoryKeychainTokenStore: KeychainTokenStore {
    private var entries: [String: CalendarTokens] = [:]

    public init() {}
    public func load(accountID: String) -> CalendarTokens? { entries[accountID] }
    public func save(_ tokens: CalendarTokens, accountID: String) { entries[accountID] = tokens }
    public func remove(accountID: String) { entries.removeValue(forKey: accountID) }
}

public struct KeychainCredentials: Sendable {
    private let service: String

    public init(service: String) { self.service = service }

    public func hasItem(account: String) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = query(account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    public func load(account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return data
    }

    public func save(_ data: Data, account: String) throws {
        let query = query(account)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        var item = query
        item[kSecValueData as String] = data
        let inserted = SecItemAdd(item as CFDictionary, nil)
        if inserted == errSecDuplicateItem {
            let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard updated == errSecSuccess else { throw KeychainError(status: updated) }
        } else if inserted != errSecSuccess {
            throw KeychainError(status: inserted)
        }
    }

    public func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
