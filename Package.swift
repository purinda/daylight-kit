// swift-tools-version: 6.0
import PackageDescription

// Client code shared by Daylight for iPhone and iPad and, later, the Mac
// app. Only Nerdstorm's own code and permissively licensed libraries belong
// here: nothing from moonlight-common-c, Sunshine or other GPL code.
let package = Package(
    name: "DaylightKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DaylightWire", targets: ["DaylightWire"]),
        .library(name: "DaylightIdentity", targets: ["DaylightIdentity"]),
    ],
    targets: [
        .target(name: "DaylightWire"),
        .target(name: "DaylightIdentity", dependencies: ["DaylightWire"]),
        .testTarget(name: "DaylightWireTests", dependencies: ["DaylightWire"]),
        .testTarget(name: "DaylightIdentityTests", dependencies: ["DaylightIdentity"]),
    ]
)
