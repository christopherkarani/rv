#!/bin/sh
# guest/mkfixture.sh app|net DIR — a tiny Swift package.
#   app: a library and one test, no dependencies (builds offline)
#   net: the same plus one GitHub dependency (must reach the network to resolve)
set -eu
kind="$1"; dir="$2"
rm -rf "$dir"; mkdir -p "$dir/Sources/SpikeKit" "$dir/Tests/SpikeKitTests"
if [ "$kind" = net ]; then
  deps='dependencies: [.package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0")],'
  target_deps='dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")]'
else
  deps=''; target_deps='dependencies: []'
fi
cat > "$dir/Package.swift" <<PKG
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SpikeKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "SpikeKit", targets: ["SpikeKit"])],
    $deps
    targets: [
        .target(name: "SpikeKit", $target_deps),
        .testTarget(name: "SpikeKitTests", dependencies: ["SpikeKit"]),
    ]
)
PKG
cat > "$dir/Sources/SpikeKit/SpikeKit.swift" <<'SRC'
public enum SpikeKit {
    public static func answer() -> Int { 6 * 7 }
}
SRC
cat > "$dir/Tests/SpikeKitTests/SpikeKitTests.swift" <<'SRC'
import XCTest
@testable import SpikeKit

final class SpikeKitTests: XCTestCase {
    func testAnswer() { XCTAssertEqual(SpikeKit.answer(), 42) }
}
SRC
