// swift-tools-version:5.10
//
// macvm — run a macOS guest on Apple silicon with Virtualization.framework,
// with a programmatic channel into the guest for automated testing.
//
//   macvm               MacVM.app: SwiftUI app for humans, and a CLI when run
//                       with a command (`MacVM.app/Contents/MacOS/MacVM exec …`).
//   macvm-guest-agent   macOS guests: runs inside the guest as a root LaunchDaemon and
//                       executes commands sent over virtio-vsock.
//   MacVMWire           framing + message types shared by the two.
//   MacVMYAML           self-contained YAML 1.2 parser / emitter / Codable
//                       (vm.yaml); tested by tests/MacVMYAMLTests.
//   MacVMBlockCache     RAM + spill-file block cache of disposable clones;
//                       tested by tests/MacVMBlockCacheTests.
//
// Self-contained: no dependencies outside the macOS SDK.  Build with
// ./build.sh, which assembles and signs MacVM.app (swift build alone
// produces a binary without the virtualization entitlement).

import PackageDescription

let package = Package(
    name: "macvm",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "MacVMWire",
            path: "src/wire"
        ),
        .target(
            name: "MacVMYAML",
            path: "src/yaml"
        ),
        .testTarget(
            name: "MacVMYAMLTests",
            dependencies: ["MacVMYAML"],
            path: "tests/MacVMYAMLTests"
        ),
        .target(
            name: "MacVMBlockCache",
            path: "src/blockcache"
        ),
        .testTarget(
            name: "MacVMBlockCacheTests",
            dependencies: ["MacVMBlockCache"],
            path: "tests/MacVMBlockCacheTests"
        ),
        .executableTarget(
            name: "macvm",
            dependencies: ["MacVMWire", "MacVMYAML", "MacVMBlockCache"],
            path: "src",
            sources: ["ui", "cli", "core"],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "macvm-guest-agent",
            dependencies: ["MacVMWire"],
            path: "src/guest-agent/macos"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
