// swift-tools-version: 6.0
import PackageDescription

// Client code shared by Daylight for iPhone and iPad and, later, the Mac
// app. Only Nerdstorm's own code and permissively licensed libraries belong
// here: nothing from moonlight-common-c, Sunshine or other GPL code.
let package = Package(
    name: "DaylightKit",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "DaylightWire", targets: ["DaylightWire"]),
        .library(name: "DaylightIdentity", targets: ["DaylightIdentity"]),
        .library(name: "DaylightAccount", targets: ["DaylightAccount"]),
        .library(name: "DaylightPairing", targets: ["DaylightPairing"]),
        .library(name: "DaylightDirect", targets: ["DaylightDirect"]),
        .library(name: "DaylightMedia", targets: ["DaylightMedia"]),
        .library(name: "DaylightInput", targets: ["DaylightInput"]),
        .library(name: "DaylightSharing", targets: ["DaylightSharing"]),
    ],
    targets: [
        .target(name: "DaylightWire"),
        .target(name: "DaylightIdentity"),
        .target(name: "DaylightAccount"),
        .target(name: "DaylightPairing", dependencies: ["DaylightIdentity"]),
        .target(name: "DaylightDirect", dependencies: ["DaylightAccount", "DaylightIdentity", "DaylightInput", "DaylightWire"]),
        .target(name: "DaylightMedia", dependencies: ["CNanors", "DaylightDirect", "DaylightWire"]),
        .target(name: "DaylightInput", dependencies: ["DaylightWire"]),
        .target(name: "DaylightSharing", dependencies: ["DaylightDirect", "DaylightWire"]),
        // nanors, unchanged. The README says where it is from.
        .target(name: "CNanors", exclude: ["LICENSE"]),
        .testTarget(name: "DaylightWireTests", dependencies: ["DaylightWire"]),
        .testTarget(name: "DaylightIdentityTests", dependencies: ["DaylightIdentity"]),
        .testTarget(name: "DaylightAccountTests", dependencies: ["DaylightAccount"]),
        .testTarget(name: "DaylightPairingTests", dependencies: ["DaylightPairing", "DaylightIdentity"]),
        .testTarget(name: "DaylightDirectTests", dependencies: ["DaylightDirect", "DaylightAccount", "DaylightIdentity", "DaylightInput"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "DaylightMediaTests", dependencies: ["DaylightMedia", "DaylightDirect", "DaylightWire"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "DaylightInputTests", dependencies: ["DaylightInput"]),
        .testTarget(name: "DaylightSharingTests", dependencies: ["DaylightSharing", "DaylightDirect", "DaylightWire"]),
    ]
)
