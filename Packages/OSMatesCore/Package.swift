// swift-tools-version: 6.2
import PackageDescription

// The modules osmatesd, osmates or osmates-remoted share with another program, as one framework the app embeds and all
// five programs load (ADR-0220). Every other package reaches them through the one product; layers and dependency
// rules: docs/architecture.md and ADR-0004.
let package = Package(
    name: "OSMatesCore",
    platforms: [.macOS("26.4")],
    products: [
        // Xcode links a product of no type statically into each program.
        .library(
            name: "OSMatesCore", type: .dynamic,
            targets: [
                "OSMatesDomain", "CMuslCrypt", "OSMatesApplication", "OSMatesProcess", "OSMatesPlatform",
                "OSMatesContracts", "OSMatesXPC", "OSMatesAPI", "OSMatesMCP", "OSMatesClients", "OSMatesStorage",
                "OSMatesVision", "OSMatesSSH", "OSMatesVmnet",
            ])
    ],
    targets: [
        .target(name: "OSMatesDomain", dependencies: ["CMuslCrypt"]),
        // musl's SHA-512-crypt, unchanged, for an installer's password hashes (ADR-0156); it narrows a rounds count it
        // has range-checked. An API later than the deployment target fails the build, as in Swift (ADR-0221).
        .target(
            name: "CMuslCrypt",
            cSettings: [
                .disableWarning("shorten-64-to-32"), .treatWarning("unguarded-availability-new", as: .error),
            ]),
        .target(name: "OSMatesApplication", dependencies: ["OSMatesDomain"]),
        // The one runner of the Mac's programs, for the adapters that start them.
        .target(name: "OSMatesProcess"),
        .target(name: "OSMatesPlatform", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"]),
        .target(name: "OSMatesContracts", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesXPC", dependencies: ["OSMatesApplication", "OSMatesContracts", "OSMatesDomain"]),
        // The API's reference, which `osmates api-reference` writes (ADR-0130).
        .target(name: "OSMatesAPI", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesMCP", dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesDomain"]),
        .target(
            name: "OSMatesClients",
            dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesContracts", "OSMatesDomain", "OSMatesProcess"]),
        .target(name: "OSMatesStorage", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"]),
        .target(name: "OSMatesVision", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesSSH", dependencies: ["OSMatesDomain"]),
        .target(name: "OSMatesVmnet", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
    ]
)
