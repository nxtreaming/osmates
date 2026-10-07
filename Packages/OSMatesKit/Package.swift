// swift-tools-version: 6.2
import PackageDescription

// Layers and dependency rules: docs/architecture.md and ADR-0004.
//
//   OSMatesDomain        values and rules, Foundation only
//   OSMatesApplication   use cases and the ports they own
//   OSMatesContracts     messages between processes (published language)
//   OSMatesXPC, OSMatesVmnet, OSMatesVirtualization, OSMatesPlatform, OSMatesMCP, OSMatesStorage, OSMatesImages
//                        adapters: each covers one technology area and never imports another adapter
//   OSMatesTesting       fakes for the ports
let package = Package(
    name: "OSMatesKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OSMatesDomain", targets: ["OSMatesDomain"]),
        .library(name: "OSMatesApplication", targets: ["OSMatesApplication"]),
        .library(name: "OSMatesContracts", targets: ["OSMatesContracts"]),
        .library(name: "OSMatesXPC", targets: ["OSMatesXPC"]),
        .library(name: "OSMatesVmnet", targets: ["OSMatesVmnet"]),
        .library(name: "OSMatesVirtualization", targets: ["OSMatesVirtualization"]),
        .library(name: "OSMatesPlatform", targets: ["OSMatesPlatform"]),
        .library(name: "OSMatesMCP", targets: ["OSMatesMCP"]),
        .library(name: "OSMatesStorage", targets: ["OSMatesStorage"]),
        .library(name: "OSMatesImages", targets: ["OSMatesImages"]),
    ],
    targets: [
        .target(name: "OSMatesDomain"),
        .target(name: "OSMatesApplication", dependencies: ["OSMatesDomain"]),
        .target(name: "OSMatesContracts", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesXPC", dependencies: ["OSMatesApplication", "OSMatesContracts", "OSMatesDomain"]),
        .target(name: "OSMatesVmnet", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesVirtualization", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesPlatform", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesMCP", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesStorage", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesImages", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesTesting", dependencies: ["OSMatesApplication", "OSMatesDomain"]),

        .testTarget(name: "OSMatesDomainTests", dependencies: ["OSMatesDomain"]),
        .testTarget(name: "OSMatesApplicationTests", dependencies: ["OSMatesApplication", "OSMatesTesting"]),
        .testTarget(name: "OSMatesXPCTests", dependencies: ["OSMatesXPC", "OSMatesContracts"]),
        .testTarget(
            name: "OSMatesMCPTests", dependencies: ["OSMatesMCP", "OSMatesApplication", "OSMatesTesting"]),
        .testTarget(name: "OSMatesStorageTests", dependencies: ["OSMatesStorage", "OSMatesDomain"]),
        .testTarget(
            name: "OSMatesImagesTests", dependencies: ["OSMatesImages", "OSMatesDomain"],
            resources: [.copy("Fixtures")]),
        // End-to-end tests against a signed build and real virtual machines. They are skipped unless
        // OSMATES_APP points at a built OSMates.app; run them with `make integration`.
        .testTarget(name: "OSMatesIntegrationTests", dependencies: ["OSMatesDomain"]),
    ]
)
