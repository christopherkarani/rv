// swift-tools-version:5.9
// rv for Mac: a window and a menu bar item over the rv command. It only draws
// what `rv app feed` says, and asks rv to do anything that changes something.

import PackageDescription

let package = Package(
    name: "RvMac",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The agents' own screens, in a terminal inside the window. MIT.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.15.0"),
    ],
    targets: [
        .executableTarget(
            name: "RvMac",
            dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/RvMac"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
