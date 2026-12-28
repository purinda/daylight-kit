# DaylightKit

Client code shared by Daylight for iPhone and iPad and, after a separate
agreed change, the Daylight Mac app: identity, pairing, the account
directory, the direct connection, media, input and sharing. No UI.

## Licence

DaylightKit is available under the [GNU General Public License, version 3](LICENSE),
with the App Store Distribution Exception included in Daylight for iOS.
The [nanors implementation](Sources/CNanors/LICENSE) retains its MIT licence.
The provenance table below identifies the origins of the other components.

The [iPhone and iPad app](https://github.com/purinda/daylight-ios) uses this kit
for connections to Daylight hosts. Its Sunshine client lives separately in
the app's GameStream package.

## Modules

| Module | Status | Responsibility |
|---|---|---|
| `DaylightWire` | Ready | Readers and writers for fixed-layout messages: big-endian, and little-endian for the fields that need it. |
| `DaylightIdentity` | Ready | The device's RSA-2048 key and self-signed certificate, the label a Mac shows for it, the pair ID, and RSA-PSS signatures bound to a pair, sender and purpose. For the kit's own modules: the pairing secret's signature and a TLS identity. |
| `DaylightAccount` | Ready, but not yet tried with Apple or a real coordinator | Exchanging a native Sign in with Apple for an account session, keeping it in this device's Keychain, and checking and ending it; deleting the account, and finding out later whether a deletion that got no answer worked; the host directory, and relaying wake requests to a host. The app shows Apple's sheet, and decides when to check. |
| `DaylightPairing` | Partly ready | Bonjour search for Daylight hosts on the local network; PIN pairing with a host, which pins the host's certificate and reads its ID and name over that pinned connection; finding a paired Mac where it last answered, by name first, or at an address such as one Bonjour found, only once it proves itself over pinned TLS; and saying what answers at an address: a paired Mac once it proves itself, or else the ID and name the host claims, which prove nothing. All of them go on only where the address leads straight to the host: the host's own IPv4 address, or a name that leads to it, never a router's forwarded port or an IPv6 address. Telling a Daylight Mac from other GameStream hosts before pairing waits on a decision. |
| `DaylightDirect` | Implemented | A paired Mac on LAN or the internet. Signed invitations, UDP reachability, QUIC with mutual TLS 1.3, launch, input, media datagrams and session lifecycle. |
| `DaylightMedia` | Started | Video and audio receive, repair and decode. Ready: a desktop's pictures, decoded in order by the device's hardware decoder, from video packets that came late, twice, out of order or not at all, as far as their parity allows; asking the Mac for a keyframe when the pictures can't go on without one; and ending a desktop whose pictures have stopped. An app plays a launched desktop with `DesktopMedia.play`, which returns once the first picture has been decoded, and is then given each picture to show. Every tenth of a second the Mac is told what has come and how long the path's queue is, which it sets its bitrate by. `DesktopMedia.sound` is the Mac's sound, if the launch asked for it and the Mac allows it. It plays once an app starts it, which an app does after activating its audio session: it puts the packets in order, rebuilds lost ones from their repair, decodes them with the system's Opus decoder and hides what is still missing, which the Mac is told of. The pictures never wait for it, and go on without it. Nothing reads what the Mac says of its bitrate. `DesktopMedia.followPointer` has the Mac say where its pointer is, as described below. |
| `CNanors` | Ready | Reed–Solomon codes in C, for `DaylightMedia` only: nanors, unchanged. |
| `DaylightInput` | Ready | Input messages for a Daylight host, byte for byte as its decoder reads them: the pointer's position and movement, mouse buttons, scrolling by notches or points, and keys by their USB HID usage, alone or as one press with its modifier keys held around it, or by the character a key types on the Mac's own layout, for shortcuts. Scrolling keeps what is too small to send for the next scroll, and never lets the host take a scroll by points for notches. Text is typed exactly as given on any keyboard layout, by hosts newer than 1.3.0. |
| `DaylightSharing` | Implemented | Clipboard text and files in both directions on the paired desktop's extra QUIC stream. The app chooses the received folder and handles pasteboard access. |

The plan and the decisions behind it are in `daylight-ios/docs/design.md`.

## Internet connections

After pairing locally, a signed-in device can use
`DirectConnector.connect(overInternetVia:)`. The directory carries a signed
invitation and answer. The pair authenticates fresh certificate fingerprints
for each attempt before sending probes. Both endpoints must be public IPv4
addresses. The only exception is the isolated loopback test network.
Clients need outbound UDP and a compatible NAT. There is no relay fallback.

The iOS simulator can ignore the source port requested by a QUIC group.
Changing it after STUN breaks the router mapping. On iOS, `MappedQUICPath`
keeps the original UDP socket connected exclusively to the verified Mac
endpoint. A private loopback socket transfers encrypted packets between
Network.framework and that socket, pinning the local port on the first QUIC
Initial. Both sockets close with the link. The desktop, clipboard and file
traffic stays on the direct path. On macOS, QUIC takes over the original
port itself. The regression checks the port observed by the host in both
modes, including rejection of the wrong ephemeral certificate.

## Sharing a desktop

Keep one `DesktopFileSharing` per playing `DirectSession`. Creation starts
sharing. Pass the app's Received folder and handle `ShareUpdate` on the
main actor. Call `stop()` when leaving the desktop to suppress pending
callbacks and discard unfinished transfers.

- `permissions` describes what this device may send or receive. The Mac
  advertises its own directions. For example, the iPhone can send files
  only if it requested that direction and the Mac permits receiving files
  at launch and when the sharing stream opens.
- Call `sendText(_:)` with the user's paste. Text is nonempty UTF-8 up to
  32 KiB without NUL. Each `textFromMac` is a new copy, even when the text
  repeats. The kit never reads or writes the system pasteboard.
- Pass a document picker URL to `sendFile(at:)`. The kit holds security
  scope during reads. The Mac can offer a file at the same time. Transfers
  have separate local IDs. Use the ID from `transfer` with `cancel(_:)`.
- Each direction allows one file up to 8 GiB. Data travels in chunks of
  up to 64 KiB with at most 512 KiB awaiting a disk receipt. A full window
  pauses file reads while clipboard and control messages can continue.
- The receiver stages data privately, verifies its length and SHA-256,
  flushes it and publishes it by exclusive rename. The Received folder
  must be on the same volume as app temporary storage. An existing name
  gets a numbered alternative. Only a completed download has a `savedAt`
  URL. The sender waits for the Mac's commit before reporting success.
- After `unreachable`, call `retry()` to try opening the stream again.
  The Mac accepts one sharing stream per desktop. Once it closes or a
  grant is revoked, `stopped` ends sharing for that session. The desktop
  can continue.

### Telling the sender where to find a file

Pass the matching `FileDestination` to `DirectSession.launch(_:over:fileDestination:)`
when the client uses a standard folder. Omit it for a custom folder.
This is a hint for the sender after a successful save. It never chooses
a path, changes permissions or acknowledges receipt of a file.

After play, the client sends one ordered media message (`0x20`) only when
the launch grants it permission to receive files and the caller supplied
a destination. Its three bytes are `01 0F` followed by `01` for Mac Downloads,
`02` for On My iPhone or `03` for On My iPad. No path or username is sent.
Older Macs ignore unknown media kinds after play. No response is expected.

## Where the Mac's pointer is

A view zoomed in on part of the desktop has to follow the Mac's pointer.
In Trackpad mode a device only says how far to move it, so the Mac has to
say where it is. Both messages are media messages on the control stream
(kind `0x20`), laid out as a version, a kind and that kind's fields, all
big-endian.

| Message | Sent by | Bytes |
|---|---|---|
| Request | The device | `01`, `04`, then `01` to begin or `00` to stop |
| Place | The Mac | `01`, `05`, then `01` if the pointer is on the display in the picture or `00` if not, then 16 bits across and 16 bits down |

The place is a fraction of the whole picture, with any black beside the
display in it: 0 is the left or top edge and 65,535 the right or bottom one.
It is where the pointer clicks, and goes to the nearest 65,535th. While the
pointer is on another display, both numbers are zero and mean nothing.

A Mac that can say where its pointer is keeps to these rules:

- It sends nothing until it is asked. A device that doesn't know of this
  never asks, and one that asks a Mac which doesn't know gets no answer.
- A device may ask at any time after it asks to play. The Mac answers each
  request to begin with the pointer's place, even an unchanged one, at once
  or as soon as its first picture has gone.
- After that it sends a place only when it differs from the last one sent,
  and at most 60 a second. Where the pointer comes to rest always goes, no
  more than a sixtieth of a second late.
- It keeps at most one place waiting to be sent. A newer one replaces it, so
  a slow connection gets fewer places, never old ones.
- Pictures, sound, input and other control messages never wait for a place.
- It stops when asked to, and when the desktop ends.

A device passes over a place that is too short, has another version, or says
neither `00` nor `01`, and over bytes after the last field. Nothing in these
messages can end a desktop. Until a first place has come, a device takes the
Mac for one that can't say.

`Tests/DaylightMediaTests/Fixtures/pointer-v1.json` has examples of each
message, with the display, picture and pointer that each place is for.

An app asks with `DesktopMedia.followPointer(_:)` and is given each place on
the connection's queue. Only the newest matters, so an app that is busy
should let it replace one it hasn't used. Give nil to have the Mac stop.

### Drawing the cursor on the receiving device

By default the cursor remains part of the picture. A client that can draw
its own cursor calls `DesktopMedia.play(session, localCursor: true, ended:)`
and installs `followCursor` before showing the desktop. When input is allowed,
the client sends the optional media message `01 06` immediately before play.
Only a Mac that accepts this request captures without the cursor and sends
the following record on the same ordered control stream.

| Offset | Field |
|---|---|
| 0–1 | Version and kind, `01 07` |
| 2 | `00` off display, `01` on display but hidden, `03` visible |
| 3–6 | Two 16-bit coordinates of the hot spot, as in the place above |
| 7 | `CursorShape` raw value. Unknown values use the arrow |
| 8–11 | Number of input messages processed since play, wrapping at 2³² |
| 12–15 | Display width and height in Mac points, 16 bits each |

All integers are big-endian. Each successful `session.send(input)` adds
`input.count` to the device's counter, including keys and buttons. A client
can apply the movement still pending to the host position. The first record
confirms cursor-free video. Until it arrives the client draws no overlay,
so an older Mac that ignores the request continues to work. The capture
mode is fixed until disconnect. `followCursor(nil)` only detaches a listener.
The latest record is replayed to new listeners and also supplies positions
for `followPointer` without a second subscription.

## Recovering video during a direct session

The receiver keeps the newest three pictures for reordering and repair.
It asks for a keyframe when a required picture falls outside that window,
the decoder needs a fresh picture, or decoding stalls for a second.
A gap that lasts one 100 ms feedback interval can still close on its own.
Keyframe requests are at least 250 ms apart.

When a paired Mac enables recovery timing, the receiver reports how long
it took to decode a picture at or beyond the first outstanding request.
Retries keep the original start time. A late repair can also end the wait.

## Changing displays during a direct session

After `DesktopMedia.play` returns, call `followDisplays` and show a picker
when `options.count > 1`. A Mac without the extension ignores the request.
A supporting Mac starts the session on its chosen display and advertises
the screens available to this connection. IDs are local to this hosting
run. A choice affects only the current session.

`chooseDisplay(id)` returns false for an unavailable or already active
screen, a concurrent request or an unsent request. When it returns true,
the observer has already received the pending choice in `switching`.
Keep `active` selected and suspend gestures until `switching` clears.
A refusal leaves the original display active and identifies the failed
choice in `failed` if it can still be retried. Passing nil to
`followDisplays` detaches the observer. Reattaching replays the latest
state if available.

All five messages travel in the existing ordered media envelope. Message
bytes below are hexadecimal, all IDs and counts are one byte, and serials
and frame numbers are unsigned 32-bit big-endian integers.

| Message | Sender | Bytes |
|---|---|---|
| Subscribe | Device | `01 0A` |
| Display list | Mac | `01 0B`, active ID, count, then ID, UTF-8 byte count and title for each display |
| Choose | Device | `01 0C`, target ID, request serial |
| Result | Mac | `01 0D`, target ID, request serial, `01` on success or `00` on failure, first frame number |
| Confirm | Device | `01 0E`, target ID, request serial |

A list contains 1–10 displays, unique nonzero IDs including the active one
and a nonblank title of 1–96 UTF-8 bytes for each. The device pauses input
before sending a choice. A matching refusal resumes it on the original
display. After success, confirmation waits for the new display's first
decoded picture or a later one, including across frame counter wrap. The
picture can arrive before the result. Confirmation goes ahead of resumed
input on the same ordered stream. A view-only session remains view-only.
If the handoff is still unconfirmed after eight seconds, the media
watchdog ends the session instead of guessing where input would go.

## Provenance

Record every file adapted from elsewhere here, for the licence review.

| Kit file | Adapted from | Note |
|---|---|---|
| `DaylightAccount/Coordinator.swift`, `DirectoryClient.swift`, `AccountSessionClient.swift` | The Daylight Mac app's `AccountDiscovery.swift`, `ConnectionRequests.swift` and `AppleAccountAPI.swift` | Nerdstorm's own code with a single author and no third-party code. The Mac repository is published under GPL-3.0. |
| `DaylightAccount/AppleSignIn.swift`, `AccountSession.swift`, and signing in in `AccountSessionClient.swift` | The coordinator's `docs/apple-auth.md` at commit 292ebbd, for the iPhone's routes, their replies and limits; and the Daylight Mac app's `AppleAccountAPI.swift`, `AppleSession.swift` and `AppleSignIn.swift` on main, for how a session is decoded and kept from being printed | As above. The coordinator's code was not opened. |
| `DaylightAccount/SessionKeychain.swift`, and `Tests/DaylightAccountTests/SyntheticKeychain.swift` | The Daylight Mac app's `AppleKeychain.swift` and `AppleSession.swift`, and its `AppleKeychainTests.swift`, on main, for the record, the Keychain item and calls, and a Keychain in memory | As above. The item can be read after the first unlock, as the design asks, where the Mac's asks for an unlocked Mac. |
| `DaylightAccount/DeviceAccount.swift`, and `Tests/DaylightAccountTests/DeviceAccountTests.swift` | The Daylight Mac app's `AppleAccount.swift`, and what its `AppleAccountTests.swift` checks, on main, for how a session is kept, replaced, checked and ended, and never left behind when the person cancels | As above. |
| `DaylightAccount/AccountDeletion.swift`, `Tests/DaylightAccountTests/AccountDeletionTests.swift`, and deleting in `AccountSessionClient.swift` | The coordinator's `docs/apple-auth.md`, `docs/kubernetes.md` and `deploy/kubernetes/base/tls-proxy.conf` at commit 794aee3, for the route and its answers, and what a proxy in front of it answers by itself | As above. New code: the Mac app doesn't delete accounts. The coordinator's code was not opened. |
| `CoordinatorOrigin(configured:)` in `DaylightAccount/Coordinator.swift`, and its tests in `Tests/DaylightAccountTests/OriginAndTokenTests.swift` | The Daylight Mac app's `AccountEndpoints.swift` and `Tests/DaylightTests/AccountEndpointTests.swift` on main, for which origin a build may name and which it refuses | As above. The same check, for the origin only. The rendezvous address isn't read yet. |
| `DaylightDirect/WakeRequest.swift` | The Daylight Mac app's `DirectWake.swift` | As above. |
| `DaylightDirect/WakeAnswer.swift` | The Daylight host's `LocalWakeAnswer.swift`, its `docs/direct-connections.md` and its `Tests/DaylightHostingTests/LocalDevice.swift` at commit d4efe23, for the answer's layout and what a device must check in it | As above. Written from those facts only, as the lead described them. |
| `DaylightDirect/LocalWake.swift`, and what `DirectConnectionError.swift` says a host's silence can mean | The Daylight host's `docs/direct-connections.md` and `LocalWakeService.swift` at commit 6e4427e, for the port, how the host tells a repeat, how long it listens, and when it refuses in silence | As above. Written from those facts only. |
| `DaylightDirect/LinkOpening.swift`, `DirectLink.swift`, `DirectConnector.swift` | The Daylight host's `DirectTransport.swift` at commit 6e4427e, whose client side they follow: the protocol's name and greeting, the stream and datagram limits, TLS settings and stream order, presenting a certificate only after the host's is accepted, and which states are normal while opening; and its `docs/direct-connections.md`, for how long and how often to try | As above. Adapted for the client only, on the network and system the kit supports. |
| `DaylightDirect/InternetConnection.swift`, `InternetInvitation.swift`, `STUNBinding.swift`, `RendezvousPort.swift`, `MappedQUICPath.swift`, `DaylightAccount/DirectoryClient.swift` | Mac dba4b20, especially DirectInvitation, DirectEndpoint, DirectMeeting, StunServer, DirectConnector, DirectSession, DirectTransport and DirectPeerIdentity. Coordinator fa91e97 discovery and inbox routes. | Swift implementation using Apple frameworks. The wire formats, signature inputs, polling contract and timing match the host. The iOS port handling is specific to the kit. |
| `DaylightDirect/Launch.swift`, `ControlMessage.swift` | The Daylight host's `DirectControl.swift` and `DirectMediaConfiguration.swift` on main (63250d9), for each message's layout, length and limits; `HostRuntime.swift` there, for how it decides a launch and what its sharing directions mean; `HostVideoEncoder.swift` and `SharingProtocol.swift` there, for the codec and sharing values; and `DirectHostSession.swift` at commit d4efe23, for when it acts on each message | As above. Written from those facts only. The host uses one set of messages for both ends. The kit has one for each end, and refuses a launch outside the host's limits when it is made. |
| `Tests/DaylightDirectTests/LaunchTests.swift`, `ControlMessageTests.swift` | The Daylight host's `Tests/DaylightHostingTests/DirectControlTests.swift` on main (63250d9), for the launch request and reply used as examples | As above. The bytes were worked out by hand from the layout, and the host's rules are stated in the tests' own words. |
| `DaylightDirect/ControlChannel.swift`, `DirectSession.swift` | The Daylight host's `DirectControlChannel.swift` and `DirectClientSession.swift` on main (63250d9), for how the client end reads the stream, pings, bounds what waits to be sent, launches, plays and ends; and `DirectHostSession.swift` at commit d4efe23, for how the host answers and how long it waits | As above. Adapted, with the media kept behind a protocol, a launch reply checked against its request, and no round-trip time. |
| `Tests/DaylightDirectTests/SyntheticWakePort.swift` | The Daylight host's `LocalWakeSocket.swift` and `LocalWakeAnswer.swift` at commit d4efe23, for how it reads a request and lays out its answer | As above. It shares no code with the client it tests, except the kit's signing. |
| `Tests/DaylightDirectTests/SyntheticLinkHost.swift` | The host's side of the Daylight host's `DirectTransport.swift` at commit 6e4427e | As above. It shares no code with the client it tests, except the device identity it presents. |
| `Tests/DaylightDirectTests/Fixtures/direct-v1.json` and `HostRecordingTests.swift` | The Daylight host's `Tests/DaylightHostingTests/Fixtures/direct-v1.json`, copied unchanged, and `DirectWireRecordingTests.swift` beside it for what each part is, at commit 6e4427e | As above. The recording's keys were discarded, so it can be checked but not made again. |
| `DaylightPairing/DiscoveredHost.swift`, `HostSearch.swift` | The Daylight Mac app's `ComputerDiscovery.swift`, and the host's `HostDiscovery.swift` for what a host publishes | As above. Host name checks, the display name, and one entry per Mac across interfaces. |
| `DaylightPairing/BonjourBrowser.swift` | The Daylight Mac app's `Bonjour.swift` | As above. The DNS-SD resolve and its callback context. Browsing uses `NWBrowser` instead. |
| `DaylightIdentity/DeviceIdentity.swift`, `nameOnMac` only | The Daylight host's `HostPanelModel.swift` (`HostDevice.name(for:)`) | As above. The label a Mac shows for a pairing device, computed the same way. |
| `DaylightPairing/PairingError.swift` | The Daylight host's `HostPairing.swift` and the replies in `HostRuntime.swift` | As above. Which failures the client can tell apart, from how the host ends each request. |
| `DaylightPairing/PairingPIN.swift`, `PairingCrypto.swift` | The Daylight host's `HostPairing.swift` | As above. The PIN, the key made from it and the challenge arithmetic, worked out from the host's side and its tests. The Mac app relies on moonlight-common-c for its client side, and none of it was opened. |
| `DaylightPairing/PairingCertificate.swift` | The Daylight host's `HostPairing.swift`, for the keys it accepts and the signature value it hashes. The PEM layout follows the Mac app's `PairingStore.swift` (`ClientCredentials.certificateDER`) | As above. |
| `DaylightPairing/PairingHTTP.swift` | The request reader in the Daylight host's `ControlListener.swift` and `HostRequestListener.swift`, and the responses in `HostRuntime.swift` | As above. |
| `DaylightPairing/HostReply.swift` | The replies in the Daylight host's `HostRuntime.swift` and `HostPairing.swift`, its `HostRoute.swift` for the one address it serves on, and its `Tests/DaylightHostingTests/ControlTests.swift`, which reads the host's ID as a UUID and its address as `LocalIP` | As above. |
| `Tests/DaylightPairingTests/HostReplyTests.swift`, the two `/serverinfo` fixtures only | The Daylight host's `Tests/DaylightHostingTests/Fixtures/anonymous.xml` and `paired-busy.xml` | As above. |
| `DaylightPairing/HTTPExchange.swift` | The Daylight host's `ControlListener.swift`, `HostRequestListener.swift` and `HostPairing.swift`, for one request per connection and how a held request is withdrawn | As above. |
| `Tests/DaylightPairingTests/SyntheticHost.swift` | The Daylight host's `HostPairing.swift`, `HostRuntime.swift` and `ControlListener.swift`, and its `paired-busy.xml` fixture for what it tells a device it trusts | As above. A test host with its own arithmetic, so it shares no code with the client it tests. |
| `DaylightPairing/AnsweringHost.swift` | The Daylight host's `HostRoute.swift`, for the one IPv4 address it serves on; and, for which addresses as given it accepts, the Daylight Mac app's checks after pairing, as the lead described them in words | As above. The lead read the Mac app's code for those checks; it was not opened for the kit. The Mac app takes only an IPv4 address or a `.local` name. The kit also takes any other name, held to the same check as the address it leads to, as agreed for the iPhone app's Enter Address on 2026-12-22. |
| `DaylightPairing/PairingClient.swift`, `PairedHost.swift` | The Daylight host's `HostPairing.swift` and the replies in `HostRuntime.swift` | As above. The client side of the exchange was worked out from the host's side and its tests. The Mac app relies on moonlight-common-c for its client side, and none of it was opened. The address checks before the PIN and after pairing are those of `AnsweringHost.swift`. |
| `DaylightPairing/PairedHostCheck.swift` | The Daylight host's `HostRuntime.swift`, for what it answers a device it trusts and one it does not; `HostPairing.swift` and `ControlListener.swift`, for the devices its TLS listener accepts; and `HostRoute.swift`, for the one address it serves on | As above. Each check follows from the host's side listed here, and no code was copied, except which addresses it goes on from: that is the rule of `AnsweringHost.swift`. The checks also match those of the Mac app's `SunshineSessionClient.swift` and `SunshineResponse.swift`. Lines 60–129, 150–240 and 303–309 of the first, a few single lines of it found by search, and lines 25–62 of the second were read on 2026-12-21 (UTC), before the rule against opening first-party files that import CMoonlight. `SunshineSessionClient.swift` imports CMoonlight; the lead found its one moonlight-common-c call outside those lines. Lines 1–75 and 190–235 of it, and the code around `beginDirectConnection`, were read on 2026-12-20 for work on the Mac app itself. |
| `DaylightInput/InputMessage.swift`, `Pointer.swift`, `MouseButton.swift`, `Scroll.swift`, `Scrolling.swift`, `Keys.swift` | The Daylight host's `Rust/daylight-host/src/input.rs` at commit 88c4743, for the layout, discriminators, byte order, sizes and field ranges of each message and what the host refuses; and its `Sources/DaylightHosting/MacInput.swift` on main (last changed in dc1ebd6), for how the host uses a position, a movement, each button, a scroll and a key, and for the key codes and modifier bits it reads | As above. Written from those facts only: no code, names, comments or structure were carried over. Each key's usage is from the USB HID Usage Tables' keyboard page, a public standard. Which keys carry the extended bit, and Keypad = sent as the = key, follow Daylight's Mac client as the lead described it in words; its code was not opened. Splitting a scroll by points that would be a multiple of 120, as 117 then 3, was the lead's suggestion. Expanding one press into its modifier keys was the lead's request; the left-hand keys, their order and the modifiers each message carries were chosen for the kit. Pressing the key for a character follows the host at commit 816c965, as for `Text.swift`. |
| `DaylightInput/Text.swift` | The Daylight host's `Rust/daylight-host/src/input.rs` at commit 816c965, for the message's layout, its longest text and which characters the host refuses; and its `Sources/DaylightHosting/MacInput.swift` and `KeyboardLayout.swift` at the same commit, for how the host types the text | As above. Written from those facts only, as the lead summed them up and those files confirm. Refusing the whole text rather than sending part of it, and leaving the character out of the error, were chosen for the kit. |
| `Tests/DaylightInputTests/HostRules.swift`, `HostRulesTests.swift`, `TextTests.swift`, `PointerTests.swift`, `ButtonAndScrollTests.swift`, `ScrollingTests.swift`, `KeyTests.swift`, `PressTests.swift` | The Daylight host's `Rust/daylight-host/tests/input.rs` at commit 88c4743, and at 816c965 for text, and its `MacInput.swift` for the key codes it turns into Mac keys, how it holds keys and how it scrolls | Its test messages are the known-answer vectors: the key, position, movement, button, vertical scroll and horizontal scroll messages, its released key, first position and other buttons, the text it accepts and refuses, and the changes it refuses. `HostRules` states the decoder's rules in the tests' own words, and `KeyTests` lists the key codes to check every key the kit sends, and the extended keys as the lead described the Mac client. `ScrollingTests` states in its own words how `MacInput.swift` turns scroll amounts into lines and points, and `PressTests` how it holds keys and sets each key event's modifiers, and that text takes the modifiers held. |
| `CNanors/` | [nanors](https://github.com/sleepybishop/nanors) at commit 5438d0e7a3740edd3986b3d844a0988113bfa228, the one the Mac app uses, from an archive with the SHA-256 401a2d9b4547608cf4bf627077ee954d05cc1dade593c1b673845413309e4a00 | Third-party code under the MIT licence, in `CNanors/LICENSE`, which an app that includes it must show. Unchanged: only the files that 8-bit codes need, moved into one folder with the public headers in `include`. |
| `DaylightMedia/Parity.swift` | nanors' own `rs.h` and `rs.c`, for how it is called | Written for the kit. |
| `DaylightMedia/MediaDatagram.swift` | The Daylight host's `DirectMediaLink.swift` at commit f285542, for the envelope's layout, version and channels, and its `docs/direct-connections.md` | Nerdstorm's own code with a single author. Written from those facts only. |
| `DaylightMedia/VideoPacket.swift`, `PacketBlock.swift`, `ArrivingPicture.swift`, `PictureStream.swift` | The Daylight Mac app's `DirectVideoReceiver.swift` at commit 4532635, for the layout of a packet and a picture, the shapes of block, which bytes parity can rebuild, what is refused, how far pictures may be out of order, and when a keyframe is needed; and the host's `docs/direct-connections.md` | As above. Adapted. Neither the Rust code that makes the packets nor the C that checks and repairs them was opened, nor any GameStream client or host. |
| `DaylightMedia/MediaReceiver.swift` | The Daylight Mac app's `DirectMediaReceiver.swift` at commit f285542, for asking for one datagram at a time, how many unreadable ones in a row end the desktop, and looking at how the media is doing every 100 ms | As above. Adapted, for video only so far. The Mac's separate limits on how long no datagram comes are left out: no picture is decoded for as long either, which ends the desktop after the same time. |
| `DaylightMedia/PictureStart.swift`, `NALUnits.swift`, `PictureContents.swift` | The Daylight Mac app's `VideoAccessUnit.swift` at commit 0c58b50, for which NAL units a picture may have, what comes before its slices, which parameter sets each codec needs, and how the units are laid out for the decoder | As above. The Mac's receiver checks the start of a picture in C, which was not opened, so what the two refuse may differ. |
| `DaylightMedia/HardwareDecoder.swift` | The Daylight Mac app's `VideoDecoder.swift` at commit 83904aa, for how it sets the system's decoder up and when it sets it up again, the sizes it takes, decoding several pictures at once, and what counts as a picture that couldn't be decoded | As above. Adapted. Holding pictures to the sizes a launch allows was chosen for the kit. |
| `DaylightMedia/DecodingQueue.swift` | The Daylight Mac app's `DirectMediaDelivery.swift` at commit 0dc979d, for how many pictures may wait and be decoded at once, what is dropped when one finds no room or can't be decoded, and that a keyframe takes the place of those waiting | As above. Adapted. Reporting the newest picture lost with one that couldn't be decoded was chosen for the kit. |
| `DaylightMedia/MediaMessage.swift` | The Daylight Mac app's `DirectMediaControl.swift` at commit fffb20f, for the layout of a request for a keyframe and what its number means, and the layout of a report and what each field counts; and the host's `docs/direct-connections.md` | As above. Written from those facts only. |
| `DaylightMedia/PointerPlace.swift`, the request for it in `MediaMessage.swift`, and `Tests/DaylightMediaTests/PointerPlaceTests.swift` with `Fixtures/pointer-v1.json` | The Daylight Mac app's `DirectMediaControl.swift` at commit fffb20f, for how a media message begins, which kinds are taken, and that both ends pass over kinds they don't know and bytes at the end | New messages, designed here for the Mac to follow. The examples were worked out with fractions, by neither end's code. |
| `DaylightMedia/PathMeasure.swift` | The Daylight Mac app's `DirectMediaFeedback.swift` at commit fffb20f, for what a report measures: which datagrams count and how many sequence numbers are remembered, that a delay is only compared with other delays, and that the standing queue is the least delay since the last report over the least of the last ten seconds, to the nearest millisecond; its `DirectMediaReceiver.swift` at commit f285542, for a report at every look, whether or not anything came, counting sound and video alike; and the host's `docs/direct-connections.md` | As above. Written from those facts only. |
| `DaylightMedia/SoundPacket.swift`, `SoundBlock.swift`, `SoundQueue.swift` | The Daylight host's `docs/direct-connections.md` at commit 41d8d98, for the packets and the repair; and the Daylight Mac app's `DirectAudioReceiver.swift` at commit 5d8fbd8, for how a Mac waits for late packets: when one is late, how many gaps to play before stopping, how much to have before beginning, and looking twice a second at the least there was | As above. Adapted for the kit's own output, which has room for more. How it learns what an unsteady path needs, and gives that up again, is new. |
| `Tests/DaylightMediaTests/Fixtures/sound-repair-v1.json` and `sound-tone-v1.json` | The Daylight host's `Tests/DaylightHostingTests/Fixtures/audio-repair-v1.json` at commit 41d8d98, worked out from its document, and `audio-tone-v1.json` at commit 56dc8a3, made by its Opus encoder | As above. Copied unchanged. The tone is made up, and nothing was recorded from a Mac's sound. |
| `DaylightMedia/VideoRecovery.swift` | The Daylight Mac app's `DirectMediaKeyframes.swift` and `DirectVideoWatchdog.swift` at commit c7591a5 and `DirectMediaReceiver.swift` at commit f285542, for when a keyframe is asked for and how often, which number the request carries, what counts as progress, and how long a desktop without pictures is kept | As above. Written from those facts only, as one set of rules that is told the time. |
| `Tests/DaylightMediaTests/SyntheticVideo.swift`, `SyntheticParity.swift` | The same facts as the code they test | As above. They share no code with it. The parity is worked out from the definition of the code, a byte at a time. |
| `Tests/DaylightMediaTests/SyntheticEncoder.swift` | Apple's documentation for VideoToolbox | Written for the kit. The host's encoder was not opened. It makes the pictures that the decoding tests decode, so they share no code with what they test. |
| `DaylightSharing` and its tests | Daylight Mac repository at 5d8fbd8. The sharing v1 section of `docs/host-architecture.md`, `HostRuntime.swift`, `SharingGate.swift` and `SharingTransport.swift` define framing and the grant exchange. The host's `wire.rs`, `sharing.rs` and `files.rs` specify message validation, credit and cancellation. | New Swift implementation of the Nerdstorm protocol. Tests use a scripted peer, temporary files and fixed wire examples. |

Everything else was written for the kit.

## Requirements

iOS 18 or macOS 14, Swift 6, Xcode 16 or later.

## Testing

Tests use synthetic keys and certificates made in memory. They never read
or write the Keychain, and network tests use loopback only.

```bash
swift test
```

```bash
xcodebuild test -scheme DaylightKit-Package -destination 'platform=iOS Simulator,name=iPhone 17'
```

### Diagnosing an iOS disconnect

For a local test build only, pass
`'OTHER_SWIFT_FLAGS=$(inherited) -DDAYLIGHT_SESSION_DIAGNOSTICS'` to
`xcodebuild` for both the app and its packages. Check the package with
`swift test -Xswiftc -DDAYLIGHT_SESSION_DIAGNOSTICS`.

After a direct session ends, read
`Library/Caches/Daylight-session-diagnostics.json` in the app data container
with Xcode or `xcrun devicectl device copy from`. The phone keeps the last
16 endings locally. An instrumented client can also write up to 192
application events to `Daylight-connection-events.json` in the same
directory. Both files are limited to 64 KiB each, evict the oldest records
first and may be purged by iOS. Ordinary builds omit the recorder. No log
is sent to the host or coordinator.

Use `attemptID` to join the two files. This is a fresh random ID that the
app scopes to one dial through `SessionLog.$attemptID.withValue`. A launch
can fail before any media starts, and an alert can be presented after
an ending is recorded. Older clients have no attempt ID. An explicit
`clientStop` and a release of the direct session (`clientRelease`) are
separate outcomes. Only the app log can say why a stop was requested.

`media.recent` contains the latest six seconds of receiver reports in
half-second intervals, oldest first. `ageMs` is the age of the last
sample in each interval at teardown. Counts are cumulative. Compare
adjacent samples for changes in packet reception and decoder progress.
Peak queue delay and keyframe waits cover the whole interval.

The simulator benchmark also sets `DAYLIGHT_BENCHMARK=1` to include
`media.keyframeTrace`. The last 256 events contain only `ageMs` at
teardown, a numeric `kind` and an optional picture number. Kind 1 is
a request with the newest picture reported to the sender, if known.
Kinds 2–5 identify a keyframe assembled, decoded, discarded or refused,
respectively. Kind 6 identifies the picture that overflowed the decoder
queue. Use `media.assemblyNeedsKeyframe` for a wait before decoding and
`media.awaitingKeyframe` for a wait in the decoder. Both flags reflect
the last receiver check. A missing decode event alone cannot locate
a loss because a frame may still be in flight at teardown.

Match the UTC end time to the host log. `origin` identifies the event
that ended playback and `reason` is the session result. For example, the
host may end a session while a local picture stall is waiting for the
host's reason. The entry retains both the host result and the earlier
media failure. Video packet and decoding ages are approximate, sampled
at the existing 100 ms feedback interval. A missing age indicates no
sample of that kind. A closed stream alone cannot identify a network fault.

### How long repair and decoding take

Some tests only measure, and run when asked to. They are worth reading only
from a release build with nothing else running:

```bash
TEST_RUNNER_DAYLIGHT_MEASURE=1 xcodebuild test -scheme DaylightKit-Package -configuration Release ENABLE_TESTABILITY=YES -only-testing:DaylightMediaTests/RepairTimeTests -only-testing:DaylightMediaTests/DecodeTimeTests -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

```bash
DAYLIGHT_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter "RepairTimeTests|DecodeTimeTests"
```

The decoding times of a simulator or a Mac are not an iPhone's: see below.

### Only a real iPhone can confirm

The simulator uses the Mac's network and has no mobile one. The tests show
that a connection on the local network prohibits the mobile network, and that
one with no other way to its address fails at once. Still to check on an
iPhone:

- With Wi-Fi off and mobile data on, pairing, checking a paired Mac and
  connecting to it all fail at once, not after several seconds.
- With the Mac joined to the iPhone's Personal Hotspot, all three still work.
  They should, as the iPhone reaches the Mac through the network that it
  serves, not through the mobile one.
- On Wi-Fi without internet access, with mobile data on, all three still work.
- With a VPN to the Mac's network running over mobile data, note whether they
  work. A VPN has an interface of its own, but Apple doesn't say whether
  prohibiting the mobile network also rules out a VPN that runs over it.

The simulator decodes pictures in software, on the Mac's processor. It may
take pictures that an iPhone's hardware decoder refuses, and its decoder is
never taken away. The tests show that pictures are decoded in order, that
the decoder is set up again when the pictures change or can't be decoded,
and that a decoder which the system has ended is replaced at the next
keyframe. Still to check on an iPhone:

- `DecodeTimeTests` for each codec and size: how long a picture takes, and
  how many a second come out, against the 60 or 120 a second a Mac sends.
- `HardwareDecoding.supports(.hevc)` is true on every iPhone and iPad that
  iOS 18 runs on, and the decoder that is set up says it uses hardware.
- After the app has been in the background and comes back, the next picture
  is refused and the pictures go on from the keyframe that is then asked
  for. iOS ends an app's decoder in the background, and the simulator
  doesn't.
- A desktop that runs for an hour keeps its rate as the iPhone warms up.
