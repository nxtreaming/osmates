// swift-tools-version: 6.2
import PackageDescription

// osmates-metal-probe, which `make benchmark` runs in a macOS guest through `osmates vm exec` and on the Mac, prints
// what Metal offers there as JSON (ADR-0171). MetalProbeCore holds the report, the device's facts and the benchmarks.
let package = Package(
    name: "OSMatesMetalProbe",
    platforms: [.macOS("26.4")],
    products: [
        .executable(name: "osmates-metal-probe", targets: ["osmates-metal-probe"])
    ],
    targets: [
        // MTLCreateSystemDefaultDevice answers a command-line tool only when it links Core Graphics.
        .target(name: "MetalProbeCore", linkerSettings: [.linkedFramework("CoreGraphics")]),
        .executableTarget(name: "osmates-metal-probe", dependencies: ["MetalProbeCore"]),
        .testTarget(name: "MetalProbeCoreTests", dependencies: ["MetalProbeCore"]),
    ]
)
