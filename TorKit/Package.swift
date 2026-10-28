// swift-tools-version:5.9
import PackageDescription

// Built-in Tor for Monero One: tor v0.4.9-14 from Tor.framework v409.14.1,
// prelinked so that only the tor_api.h functions are global (see
// scripts/make-tor-xcframework.sh). SHA256SUMS holds the checksums of the
// two slices.
let package = Package(
    name: "TorKit",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(name: "CTor", targets: ["CTor"]),
    ],
    targets: [
        .target(
            name: "CTor",
            dependencies: ["TorPrivate"],
            path: "Sources/CTor",
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
        .binaryTarget(
            name: "TorPrivate",
            path: "TorPrivate.xcframework"
        ),
    ]
)
