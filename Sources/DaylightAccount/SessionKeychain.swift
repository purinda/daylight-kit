import Foundation
import Security

/// The Keychain calls the session's storage makes. Tests replace them, so
/// no test reads or writes a real Keychain.
struct KeychainCalls: Sendable {
    var copy: @Sendable (CFDictionary) -> (OSStatus, CFTypeRef?)
    var add: @Sendable (CFDictionary) -> OSStatus
    var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
    var delete: @Sendable (CFDictionary) -> OSStatus

    static let system = KeychainCalls(
        copy: { query in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query, &item)
            return (status, item)
        },
        add: { SecItemAdd($0, nil) },
        update: { SecItemUpdate($0, $1) },
        delete: { SecItemDelete($0) }
    )
}

/// One password item in this device's Keychain. It is neither synchronised
/// nor restored to another device, and can be read once this device has been
/// unlocked since it started, as its pairings can. If the Keychain refuses,
/// it throws ``AccountError/keychain(_:)``, and never keeps anything
/// anywhere else.
struct SessionKeychain: Sendable {
    let service: String
    let account: String
    var calls = KeychainCalls.system

    /// The item's data, or nil only when there is no item.
    func read() throws(AccountError) -> Data? {
        var request = item
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        let (status, found) = calls.copy(request as CFDictionary)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw .keychain(status) }
        guard let data = found as? Data else { throw .keychain(errSecDecode) }
        return data
    }

    /// Makes the item, or replaces its data in one write.
    func write(_ data: Data) throws(AccountError) {
        let changes = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as
            [CFString: Any]
        var made = item.merging(changes) { $1 }
        made[kSecAttrLabel] = "Daylight account session"
        var status = calls.add(made as CFDictionary)
        if status == errSecDuplicateItem { status = calls.update(item as CFDictionary, changes as CFDictionary) }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// Removes the item, if there is one.
    func remove() throws(AccountError) {
        let status = calls.delete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
         kSecAttrSynchronizable: false]
    }
}

/// Keeps this device's session at one coordinator: its token and when it
/// expires, and whether deleting its account is still unconfirmed. That note
/// is part of the session's record, so it lasts exactly as long as the
/// session does here. One lock orders every read and write, so ending one
/// session never removes another that was kept meanwhile.
final class SessionVault: Sendable {
    private struct Record: Codable {
        let token: String
        let expiresAt: Int64
        /// Left out unless there is a deletion to confirm.
        var deletionSentAt: Int64?
        private enum CodingKeys: String, CodingKey {
            case token, expiresAt = "expires_at", deletionSentAt = "deletion_sent_at"
        }
    }

    /// Far more than a record needs.
    static let largestRecord = 1024
    private let origin: CoordinatorOrigin
    private let keychain: SessionKeychain
    private let lock = NSLock()

    /// Keeps the session under `service`, as the app names it, and `origin`.
    init(origin: CoordinatorOrigin, service: String, calls: KeychainCalls = .system) {
        self.origin = origin
        keychain = SessionKeychain(service: service, account: origin.url.absoluteString, calls: calls)
    }

    /// The session kept last, even if it has expired since, or nil if there
    /// is none. What can't be read as one counts as none.
    func session() throws -> AccountSession? {
        try lock.withLock { try kept()?.session }
    }

    /// Keeps `session`, and returns another that it takes the place of.
    func replace(with session: AccountSession) throws -> AccountSession? {
        try lock.withLock {
            let replaced = try kept()?.session
            try write(session, deletionSentAt: nil)
            return replaced?.token == session.token ? nil : replaced
        }
    }

    /// When the deletion of `session`'s account was sent, while nobody knows
    /// what became of it. Nil if there is none, or `session` isn't kept.
    func unconfirmedDeletion(of session: AccountSession) throws -> Date? {
        try lock.withLock {
            guard let kept = try kept(), kept.session.token == session.token else { return nil }
            return kept.deletionSentAt
        }
    }

    /// Notes that the deletion of `session`'s account is sent at `sentAt`,
    /// or with nil that it is no longer unconfirmed. False if `session` isn't
    /// kept, and then nothing is noted.
    @discardableResult
    func noteDeletion(of session: AccountSession, sentAt: Date?) throws -> Bool {
        try lock.withLock {
            guard let kept = try kept(), kept.session.token == session.token else { return false }
            try write(kept.session, deletionSentAt: sentAt)
            return true
        }
    }

    /// Forgets `session`. Another one kept since then stays.
    func remove(_ session: AccountSession) throws {
        try lock.withLock {
            if let kept = try kept(), kept.session.token != session.token { return }
            try keychain.remove()
        }
    }

    private func write(_ session: AccountSession, deletionSentAt: Date?) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // The next whole second, so that no time since then is overstated.
        let sentAt = deletionSentAt.map { Int64($0.timeIntervalSince1970.rounded(.up)) }
        try keychain.write(encoder.encode(Record(token: session.token.value,
                                                 expiresAt: Int64(session.expiresAt.timeIntervalSince1970),
                                                 deletionSentAt: sentAt)))
    }

    private func kept() throws -> (session: AccountSession, deletionSentAt: Date?)? {
        guard let data = try keychain.read(), data.count <= Self.largestRecord,
              let record = try? JSONDecoder().decode(Record.self, from: data), record.expiresAt > 0,
              let token = try? SessionToken(record.token) else { return nil }
        return (AccountSession(origin: origin, token: token,
                               expiresAt: Date(timeIntervalSince1970: TimeInterval(record.expiresAt))),
                record.deletionSentAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }
}
