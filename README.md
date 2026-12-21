# DaylightKit

Client code shared by Daylight for iPhone and iPad and, after a separate
agreed change, the Daylight Mac app: identity, pairing, the account
directory, the direct connection, media, input and sharing. No UI.

Only Nerdstorm's own code and permissively licensed libraries belong here.
Nothing from moonlight-common-c, Sunshine or other GPL code, so the iOS app
can ship on the App Store. Where behaviour must match the Mac app or host,
the kit is written against the Daylight implementation and tested with
known-answer vectors computed independently. The licence is Nerdstorm's
decision before the first release.

## Modules

| Module | Status | Responsibility |
|---|---|---|
| `DaylightWire` | Ready | Big-endian readers and writers for fixed-layout messages. |
| `DaylightIdentity` | Ready | The device's RSA-2048 key and self-signed certificate, the pair ID, and RSA-PSS signatures bound to a pair, sender and purpose. |
| `DaylightAccount` | Planned | Native Sign in with Apple exchange, the host directory, signed wake requests, account deletion. |
| `DaylightPairing` | Planned | Bonjour search and the PIN pairing exchange with a Daylight host. |
| `DaylightDirect` | Planned | Rendezvous, signed claims, QUIC with pinned TLS 1.3, control protocol. |
| `DaylightMedia` | Planned | Video and audio receive, repair and decode. |
| `DaylightInput` | Planned | Pointer, keyboard and text input payloads. |
| `DaylightSharing` | Planned | Clipboard and files on the connection's extra stream. |

The plan and the decisions behind it are in `daylight-ios/docs/design.md`.

## Requirements

iOS 17 or macOS 14, Swift 6, Xcode 16 or later.

## Testing

Tests use synthetic keys and certificates made in memory. They never read
or write the Keychain, and network tests use loopback only.

```bash
swift test
```

```bash
xcodebuild test -scheme DaylightKit-Package -destination 'platform=iOS Simulator,name=iPhone 17'
```
