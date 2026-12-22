import Foundation
import Security
import Testing
@testable import DaylightAccount

/// Keeping the session, with a Keychain in memory.
struct SessionVaultTests {
    private typealias Value = SyntheticKeychain.Value
    private let keychain = SyntheticKeychain()
    private let origin = try! CoordinatorOrigin(URL(string: "https://daylight.example")!)

    private func vault(at origin: CoordinatorOrigin? = nil) -> SessionVault {
        SessionVault(origin: origin ?? self.origin, service: "test.account", calls: keychain.calls)
    }

    private func session(_ digits: String, until seconds: TimeInterval = 1_800_000_000) throws -> AccountSession {
        AccountSession(origin: origin, token: try SessionToken(String(repeating: digits, count: 32)),
                       expiresAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func keepsOneItemThatStaysOnThisDevice() throws {
        let first = try session("a1"), second = try session("b2", until: 1_900_000_000)
        #expect(try vault().session() == nil)
        #expect(try vault().replace(with: first) == nil)
        #expect(try vault().session() == first)
        #expect(try vault().replace(with: second) == first)
        #expect(try vault().session() == second)
        #expect(keychain.items.count == 1)

        let item: [String: Value] = [
            kSecClass as String: .text(kSecClassGenericPassword as String),
            kSecAttrService as String: .text("test.account"),
            kSecAttrAccount as String: .text("https://daylight.example"),
            kSecAttrSynchronizable as String: .flag(false),
        ]
        let unlocked = Value.text(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        for call in keychain.recorded {
            // Every call names the whole item, so none touches another app's
            // or a synchronised one.
            #expect(call.query.merging(item) { $1 } == call.query)
            switch call.call {
            case .add:
                #expect(call.query[kSecAttrAccessible as String] == unlocked)
                #expect(call.query[kSecAttrLabel as String] == .text("Daylight account session"))
            case .update:
                #expect(call.changes[kSecAttrAccessible as String] == unlocked)
            case .copy, .delete: break
            }
        }
        #expect(keychain.recorded.map(\.call).filter { $0 != .copy } == [.add, .add, .update])
    }

    /// The caller ends what was replaced, which must never be what is kept.
    @Test func neverSaysASessionReplacedItself() throws {
        #expect(try vault().replace(with: session("a1")) == nil)
        #expect(try vault().replace(with: session("a1")) == nil)
        #expect(try vault().session() == session("a1"))
    }

    @Test func keepsOnlyTheTokenAndWhenItExpires() throws {
        _ = try vault().replace(with: session("a1"))
        let kept = try #require(keychain.items.first)
        #expect(String(decoding: kept, as: UTF8.self)
                == #"{"expires_at":1800000000,"token":"\#(String(repeating: "a1", count: 32))"}"#)
    }

    @Test func keepsEachCoordinatorsSessionApart() throws {
        let other = vault(at: try CoordinatorOrigin(URL(string: "https://other.example")!))
        _ = try vault().replace(with: session("a1"))
        #expect(try other.session() == nil)
        try other.remove(session("a1"))
        #expect(try vault().session() == session("a1"))
    }

    /// The app says that a session has expired, so it has to hear of one.
    @Test func stillReturnsASessionThatHasExpired() throws {
        let old = try session("a1", until: 1)
        _ = try vault().replace(with: old)
        #expect(try vault().session() == old && old.hasExpired())
        let now = Date(timeIntervalSince1970: 1)
        #expect(old.hasExpired(at: now) && !old.hasExpired(at: now - 1))
    }

    @Test(arguments: ["", "{}", #"{"token":"A1","expires_at":1800000000}"#,
                      #"{"expires_at":0,"token":"\#(String(repeating: "a1", count: 32))"}"#,
                      #"{"expires_at":1800000000,"token":"\#(String(repeating: "a1", count: 32))"}"#
                          + String(repeating: " ", count: 1024)])
    func countsWhatItCannotReadAsNone(_ text: String) throws {
        _ = try vault().replace(with: session("a1"))
        keychain.overwrite(with: Data(text.utf8))
        #expect(try vault().session() == nil)
        // A new session takes its place, and signing out removes it.
        #expect(try vault().replace(with: session("b2")) == nil)
        #expect(try vault().session() == session("b2"))
        keychain.overwrite(with: Data(text.utf8))
        try vault().remove(session("b2"))
        #expect(keychain.items.isEmpty)
    }

    @Test func forgetsOnlyTheSessionItIsAskedTo() throws {
        _ = try vault().replace(with: session("a1"))
        _ = try vault().replace(with: session("b2"))
        try vault().remove(session("a1"))
        #expect(try vault().session() == session("b2"))
        try vault().remove(session("b2"))
        #expect(try vault().session() == nil && keychain.items.isEmpty)
        // There is nothing left to forget, which is no failure.
        try vault().remove(session("b2"))
    }

    // MARK: A deletion that is unconfirmed

    @Test func notesAnUnconfirmedDeletionWithItsSession() throws {
        let kept = try session("a1"), sentAt = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(try !vault().noteDeletion(of: kept, sentAt: sentAt) && keychain.items.isEmpty)
        _ = try vault().replace(with: kept)
        let without = try #require(keychain.items.first)
        #expect(try vault().unconfirmedDeletion(of: kept) == nil)

        #expect(try vault().noteDeletion(of: kept, sentAt: sentAt))
        let token = String(repeating: "a1", count: 32)
        #expect(keychain.items.map { String(decoding: $0, as: UTF8.self) }
                == [#"{"deletion_sent_at":1790000000,"expires_at":1800000000,"token":"\#(token)"}"#])
        // The session reads as it did.
        #expect(try vault().session() == kept)
        #expect(try vault().unconfirmedDeletion(of: kept) == sentAt)

        // Settling it leaves the record as it was.
        #expect(try vault().noteDeletion(of: kept, sentAt: nil))
        #expect(try vault().unconfirmedDeletion(of: kept) == nil && keychain.items == [without])
    }

    /// Whole seconds are kept, and a deletion never seems to be older than it is.
    @Test func roundsTheTimeOfADeletionUp() throws {
        _ = try vault().replace(with: session("a1"))
        try vault().noteDeletion(of: session("a1"), sentAt: Date(timeIntervalSince1970: 1_790_000_000.25))
        #expect(try vault().unconfirmedDeletion(of: session("a1")) == Date(timeIntervalSince1970: 1_790_000_001))
    }

    @Test func losesTheNoteWithItsSession() throws {
        let old = try session("a1"), new = try session("b2"), sentAt = Date(timeIntervalSince1970: 1_790_000_000)
        _ = try vault().replace(with: old)
        try vault().noteDeletion(of: old, sentAt: sentAt)
        _ = try vault().replace(with: new)
        #expect(try vault().unconfirmedDeletion(of: old) == nil && vault().unconfirmedDeletion(of: new) == nil)
        // A late answer about the old one leaves the new one alone.
        #expect(try !vault().noteDeletion(of: old, sentAt: sentAt))
        #expect(try vault().session() == new && vault().unconfirmedDeletion(of: new) == nil)

        try vault().noteDeletion(of: new, sentAt: sentAt)
        #expect(try vault().unconfirmedDeletion(of: old) == nil)
        try vault().remove(new)
        #expect(keychain.items.isEmpty)
    }

    @Test func saysWhenTheKeychainRefuses() throws {
        let locked = errSecInteractionNotAllowed
        _ = try vault().replace(with: session("a1"))
        keychain.refuse(.copy, with: locked)
        #expect(throws: AccountError.keychain(locked)) { try vault().session() }
        #expect(throws: AccountError.keychain(locked)) { try vault().replace(with: session("b2")) }
        #expect(throws: AccountError.keychain(locked)) { try vault().remove(session("a1")) }
        #expect(throws: AccountError.keychain(locked)) { try vault().unconfirmedDeletion(of: session("a1")) }
        #expect(throws: AccountError.keychain(locked)) { try vault().noteDeletion(of: session("a1"), sentAt: Date()) }
        keychain.refuse(.copy, with: nil)
        for call in [SyntheticKeychain.Call.add, .update] {
            keychain.refuse(call, with: errSecNotAvailable)
            #expect(throws: AccountError.keychain(errSecNotAvailable)) { try vault().replace(with: session("b2")) }
            #expect(throws: AccountError.keychain(errSecNotAvailable)) {
                try vault().noteDeletion(of: session("a1"), sentAt: Date())
            }
            keychain.refuse(call, with: nil)
        }
        keychain.refuse(.delete, with: errSecNotAvailable)
        #expect(throws: AccountError.keychain(errSecNotAvailable)) { try vault().remove(session("a1")) }
        #expect(try vault().session() == session("a1"))
    }
}
