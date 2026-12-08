// swift-tools-version: 6.2
import PackageDescription

// The suites that run a signed build and real machines, apart from OSMatesKit so that its unit tests build without
// them; `make integration` and the base, soak and contract goals run them (ADR-0006).
let package = Package(
    name: "OSMatesIntegration",
    platforms: [.macOS("26.4")],
    dependencies: [
        .package(path: "../OSMatesCore"),
        .package(path: "../OSMatesKit"),
    ],
    targets: [
        // Skipped unless OSMATES_APP points at a signed build. Fixtures are read by path so they can be edited between
        // test executions.
        .testTarget(
            name: "OSMatesIntegrationTests",
            dependencies: [
                .product(name: "OSMatesCore", package: "OSMatesCore"),
                .product(name: "OSMatesAudio", package: "OSMatesKit"),
                .product(name: "OSMatesImages", package: "OSMatesKit"),
                .product(name: "OSMatesIntegrationSupport", package: "OSMatesKit"),
                .product(name: "OSMatesReports", package: "OSMatesKit"),
                .product(name: "OSMatesSBOM", package: "OSMatesKit"),
                .product(name: "OSMatesTesting", package: "OSMatesKit"),
                .product(name: "OSMatesThirdParty", package: "OSMatesKit"),
            ],
            exclude: ["Fixtures"])
    ]
)
