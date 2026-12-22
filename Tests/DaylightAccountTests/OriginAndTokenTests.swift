import Foundation
import Testing
@testable import DaylightAccount

struct OriginAndTokenTests {
    @Test(arguments: ["https://daylight.example", "https://daylight.example/", "https://daylight.example:8443",
                      "http://127.0.0.1:47993"])
    func acceptsAnHTTPSOriginOrALocalTestCoordinator(_ text: String) throws {
        let origin = try CoordinatorOrigin(URL(string: text)!)
        #expect(origin.endpoint("v1/hosts").path == "/v1/hosts")
    }

    /// So that a session kept for one spelling is found for another.
    @Test func writesEachOriginOneWay() throws {
        let origin = try CoordinatorOrigin(URL(string: "https://daylight.example")!)
        for text in ["HTTPS://Daylight.Example", "https://daylight.example:443/", "https://DAYLIGHT.example/"] {
            #expect(try CoordinatorOrigin(URL(string: text)!) == origin)
        }
        #expect(origin.url.absoluteString == "https://daylight.example")
        #expect(try CoordinatorOrigin(URL(string: "https://daylight.example:8443")!) != origin)
    }

    @Test(arguments: ["http://daylight.example", "http://127.0.0.1:80", "http://localhost:8080",
                      "https://daylight.example/v1", "https://daylight.example?x=1", "https://user@daylight.example",
                      "https://daylight.example#top", "ftp://daylight.example", "https://daylight.example:0"])
    func refusesAnythingElse(_ text: String) {
        #expect(throws: AccountError.invalidOrigin) { try CoordinatorOrigin(URL(string: text)!) }
    }

    @Test func readsTheOriginAnAppWasBuiltFor() throws {
        let origin = try CoordinatorOrigin(configured: "https://daylight.example")
        #expect(origin == (try CoordinatorOrigin(URL(string: "https://daylight.example")!)))
        #expect(origin.url.absoluteString == "https://daylight.example")
        #expect(try CoordinatorOrigin(configured: "https://Daylight.Example") == origin)
    }

    /// A build names its origin one way, so that nothing in it can point a
    /// sign-in anywhere else: not at a test coordinator, a port or a path.
    @Test(arguments: ["", "https://", "daylight.example", "http://daylight.example", "http://127.0.0.1:47993",
                      "HTTPS://daylight.example", " https://daylight.example", "https://daylight.example ",
                      "https://daylight.example/", "https://daylight.example:443", "https://daylight.example:8443",
                      "https://daylight.example/v1", "https://daylight.example?token=secret",
                      "https://daylight.example#section", "https://user@daylight.example",
                      "https://day%6Cight.example", "https://dáylight.example", "$(DAYLIGHT_ACCOUNT_ORIGIN)"])
    func refusesAnyOtherOriginInABuild(_ text: String) {
        #expect(throws: AccountError.invalidOrigin) { try CoordinatorOrigin(configured: text) }
    }

    @Test func acceptsOnlySixtyFourLowercaseHexadecimalCharacters() throws {
        _ = try SessionToken(String(repeating: "0f", count: 32))
        for bad in [String(repeating: "0F", count: 32), String(repeating: "a", count: 63),
                    String(repeating: "a", count: 65), String(repeating: "g", count: 64), ""] {
            #expect(throws: AccountError.invalidCredential) { try SessionToken(bad) }
        }
    }

    @Test func neverPrintsTheToken() throws {
        let token = try SessionToken(String(repeating: "c", count: 64))
        #expect(!"\(token)".contains("ccc"))
        #expect(!String(reflecting: token).contains("ccc"))
    }

    @Test func spacesRetriesWithJitterAndRespectsShortHints() {
        let policy = RetryPolicy.interactive
        #expect(policy.delay(after: CoordinatorTransport.Refusal(status: 503, retryAfter: nil), attempt: 1,
                             random: 0) == .milliseconds(125))
        #expect(policy.delay(after: CoordinatorTransport.Refusal(status: 503, retryAfter: nil), attempt: 2,
                             random: 1) == .milliseconds(500))
        #expect(policy.delay(after: CoordinatorTransport.Refusal(status: 429, retryAfter: .seconds(3)), attempt: 1,
                             random: 0) == .seconds(3))
        #expect(policy.delay(after: CoordinatorTransport.Refusal(status: 429, retryAfter: .seconds(6)), attempt: 1,
                             random: 0) == nil)
        #expect(policy.delay(after: CoordinatorTransport.Refusal(status: 403, retryAfter: nil), attempt: 1,
                             random: 0) == nil)
        #expect(policy.delay(after: AccountError.transport(.timedOut), attempt: 1, random: 0) != nil)
        #expect(policy.delay(after: AccountError.transport(.serverCertificateUntrusted), attempt: 1,
                             random: 0) == nil)
    }
}
