// swift-tools-version:5.10
//
// macvm — run a macOS guest on Apple silicon with Virtualization.framework,
// with a programmatic channel into the guest for automated testing.
//
//   macvm               MacVM.app: SwiftUI app for humans, and a CLI when run
//                       with a command (`MacVM.app/Contents/MacOS/MacVM exec …`).
//   macvm-guest-agent   runs inside the guest as a root LaunchDaemon and
//                       executes commands sent over virtio-vsock.
//   MacVMWire           framing + message types shared by the two.
//   MacVMYAML           self-contained YAML 1.2 parser / emitter / Codable
//                       (vm.yaml); tested by Tests/MacVMYAMLTests.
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
            path: "Sources/MacVMWire"
        ),
        .target(
            name: "MacVMYAML",
            path: "Sources/MacVMYAML"
        ),
        .testTarget(
            name: "MacVMYAMLTests",
            dependencies: ["MacVMYAML"],
            path: "Tests/MacVMYAMLTests"
        ),
        .executableTarget(
            name: "macvm",
            dependencies: ["MacVMWire", "MacVMYAML"],
            path: "Sources/macvm",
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
            path: "Sources/macvm-guest-agent"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
