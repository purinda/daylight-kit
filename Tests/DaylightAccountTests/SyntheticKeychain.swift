import Foundation
import os
import Security
@testable import DaylightAccount

/// Stands in for the Keychain's calls: records each one and keeps items in
/// memory, so no test reads or writes a real Keychain.
final class SyntheticKeychain: Sendable {
    enum Call: Equatable, Sendable { case copy, add, update, delete }

    /// One call, with its attributes by name and as text or data.
    struct Recorded: Sendable {
        let call: Call
        let query: [String: Value]
        var changes: [String: Value] = [:]
    }

    enum Value: Equatable, Sendable {
        case text(String), flag(Bool), data(Data)

        init(_ value: Any) {
            switch value {
            case let data as Data: self = .data(data)
            case let text as String: self = .text(text)
            default: self = .flag(value as? Bool ?? false)
            }
        }
    }

    private struct State {
        var log: [Recorded] = []
        /// By service and account.
        var items: [String: Data] = [:]
        var refusals: [Call: OSStatus] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var recorded: [Recorded] { state.withLock { $0.log } }
    /// The data of every item.
    var items: [Data] { state.withLock { Array($0.items.values) } }

    /// Refuses every `call` from now on with `status`, or none if nil.
    func refuse(_ call: Call, with status: OSStatus?) { state.withLock { $0.refusals[call] = status } }

    /// Puts `data` in place of every item.
    func overwrite(with data: Data) { state.withLock { $0.items = $0.items.mapValues { _ in data } } }

    var calls: KeychainCalls {
        KeychainCalls(
            copy: { [self] query in
                let (status, data) = perform(.copy, query) { items, item in
                    items[item].map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
                }
                return (status, data as CFData?)
            },
            add: { [self] item in
                let data = Self.values(item)[kSecValueData as String]
                return perform(.add, item) { items, item in
                    guard items[item] == nil else { return (errSecDuplicateItem, nil) }
                    if case .data(let data)? = data { items[item] = data }
                    return (errSecSuccess, nil)
                }.0
            },
            update: { [self] query, changes in
                let changes = Self.values(changes)
                return perform(.update, query, changes) { items, item in
                    guard items[item] != nil else { return (errSecItemNotFound, nil) }
                    if case .data(let data)? = changes[kSecValueData as String] { items[item] = data }
                    return (errSecSuccess, nil)
                }.0
            },
            delete: { [self] query in
                perform(.delete, query) { items, item in
                    (items.removeValue(forKey: item) == nil ? errSecItemNotFound : errSecSuccess, nil)
                }.0
            }
        )
    }

    private func perform(_ call: Call, _ query: CFDictionary, _ changes: [String: Value] = [:],
                         _ body: @Sendable (inout [String: Data], String) -> (OSStatus, Data?)) -> (OSStatus, Data?) {
        let query = Self.values(query)
        return state.withLock { state in
            state.log.append(Recorded(call: call, query: query, changes: changes))
            if let status = state.refusals[call] { return (status, nil) }
            let item = "\(String(describing: query[kSecAttrService as String])) "
                + String(describing: query[kSecAttrAccount as String])
            return body(&state.items, item)
        }
    }

    private static func values(_ dictionary: CFDictionary) -> [String: Value] {
        ((dictionary as NSDictionary) as? [String: Any] ?? [:]).mapValues(Value.init)
    }
}
