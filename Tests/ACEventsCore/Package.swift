// swift-tools-version:5.9
//
// Manic MP: the Animal Crossing calendar and save reader, built and tested
// without the app. Sources/ACEventsCore holds symlinks to the two
// Foundation-only files of ManicEmu/Sources/Business/ACEvents.
//
//   swift test --package-path Tests/ACEventsCore
//   docker run --rm -v "$PWD":/w -w /w swift:6.0 swift test --package-path Tests/ACEventsCore
//
// SPDX-License-Identifier: AGPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "ACEventsCore",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ACEventsCore"),
        .testTarget(name: "ACEventsCoreTests", dependencies: ["ACEventsCore"]),
    ]
)
