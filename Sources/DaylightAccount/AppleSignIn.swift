import Foundation

/// The coordinator's one-use nonce for showing Apple's sheet once. Ask for
/// a new one each time, and keep it in memory only. It is never printed.
public struct SignInNonce: Equatable, Sendable {
    /// 64 lowercase hexadecimal characters, for
    /// `ASAuthorizationAppleIDRequest.nonce` exactly as they are.
    public let value: String

    init(_ value: String) throws(AccountError) {
        guard SessionToken.isValid(value) else { throw .invalidResponse }
        self.value = value
    }
}

/// What the person confirmed on Apple's sheet: Apple's one-use code, with
/// the nonce the sheet was shown with. The coordinator redeems it once,
/// within five minutes. It is never printed.
///
/// The app shows the sheet and asks Apple for no scopes, so Apple gives
/// neither a name nor an email address. Apple's identity token stays in the
/// app: the coordinator gets its own from Apple.
public struct AppleSignIn: Sendable {
    /// The coordinator accepts no longer code.
    static let longestCode = 512

    let nonce: SignInNonce
    let code: String

    /// `code` is `ASAuthorizationAppleIDCredential.authorizationCode`.
    /// Throws ``AccountError/invalidCredential`` if it can't be one.
    public init(nonce: SignInNonce, code: Data) throws(AccountError) {
        guard (1...Self.longestCode).contains(code.count), code.allSatisfy({ (0x21...0x7E).contains($0) })
        else { throw .invalidCredential }
        self.nonce = nonce
        self.code = String(decoding: code, as: UTF8.self)
    }
}

extension SignInNonce: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "SignInNonce(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension AppleSignIn: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "AppleSignIn(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
