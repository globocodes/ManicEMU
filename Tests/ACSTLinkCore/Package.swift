// swift-tools-version:5.9
// Manic MP: the Animal Crossing shared-town pipe (BP-ST-I3), compiled off the
// device. The three Foundation-only files of
// ManicEmu/ManicEmu/Sources/Business/ACSharedTown/Link are linked into
// Sources/ACSTLinkCore and played against a model of the game's side of the
// contract. Run with ./run.sh (Swift in Docker) or `swift test` on a Mac.
import PackageDescription

let package = Package(
    name: "ACSTLinkCore",
    targets: [
        .target(name: "ACSTLinkCore"),
        .testTarget(name: "ACSTLinkCoreTests", dependencies: ["ACSTLinkCore"]),
    ]
)
