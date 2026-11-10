// swift-tools-version: 6.2
import PackageDescription

// osmates-capture, OSMates Agent's program that sends the guest's screen to a view through ScreenCaptureKit
// (ADR-0174). CaptureCore holds the wire, the grid and the capture's rules, which the tests drive without a display.
let package = Package(
    name: "OSMatesCapture",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "osmates-capture", targets: ["osmates-capture"])
    ],
    targets: [
        .target(name: "CaptureCore"),
        .executableTarget(name: "osmates-capture", dependencies: ["CaptureCore"]),
        .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"]),
    ]
)
