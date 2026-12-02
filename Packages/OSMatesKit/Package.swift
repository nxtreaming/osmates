// swift-tools-version: 6.2
import PackageDescription

// Layers and dependency rules: docs/architecture.md and ADR-0004.
let package = Package(
    name: "OSMatesKit",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OSMatesDomain", targets: ["OSMatesDomain"]),
        .library(name: "OSMatesApplication", targets: ["OSMatesApplication"]),
        .library(name: "OSMatesContracts", targets: ["OSMatesContracts"]),
        .library(name: "OSMatesXPC", targets: ["OSMatesXPC"]),
        .library(name: "OSMatesVmnet", targets: ["OSMatesVmnet"]),
        // The worker's egress filter (ADR-0086).
        .library(name: "OSMatesEgress", targets: ["OSMatesEgress"]),
        // osmatesd's credential proxy and its authority (ADR-0160).
        .library(name: "OSMatesCredentialProxy", targets: ["OSMatesCredentialProxy"]),
        .library(name: "OSMatesVirtualization", targets: ["OSMatesVirtualization"]),
        .library(name: "OSMatesPlatform", targets: ["OSMatesPlatform"]),
        .library(name: "OSMatesMCP", targets: ["OSMatesMCP"]),
        .library(name: "OSMatesClients", targets: ["OSMatesClients"]),
        // The ACP client of the person's own agent, which only the app links (ADR-0200).
        .library(name: "OSMatesACP", targets: ["OSMatesACP"]),
        // The creator's setup assistant on Apple's on-device model, which only the app links (ADR-0201).
        .library(name: "OSMatesLanguageModel", targets: ["OSMatesLanguageModel"]),
        .library(name: "OSMatesStorage", targets: ["OSMatesStorage"]),
        .library(name: "OSMatesImages", targets: ["OSMatesImages"]),
        .library(name: "OSMatesGuestAgent", targets: ["OSMatesGuestAgent"]),
        .library(name: "OSMatesHypervisor", targets: ["OSMatesHypervisor"]),
        .library(name: "OSMatesFUSE", targets: ["OSMatesFUSE"]),
        // AccessoryAccess, the USB devices the person gives OSMates, which only the worker follows (ADR-0191).
        .library(name: "OSMatesAccessories", targets: ["OSMatesAccessories"]),
        // A machine's FIDO2 security key, CTAPHID and CTAP 2.1, which only the worker links (ADR-0199).
        .library(name: "OSMatesSecurityKey", targets: ["OSMatesSecurityKey"]),
        // virglrenderer on ANGLE's OpenGL ES on Metal, the renderer of accelerated Linux guests.
        .library(name: "OSMatesVirgl", targets: ["OSMatesVirgl"]),
        .library(name: "OSMatesVision", targets: ["OSMatesVision"]),
        .library(name: "OSMatesPresentation", targets: ["OSMatesPresentation"]),
        // The words, symbols and views the app and the worker share, with their own String Catalog (ADR-0047 point 2).
        .library(name: "OSMatesInterface", targets: ["OSMatesInterface"]),
        .library(name: "OSMatesSSH", targets: ["OSMatesSSH"]),
        .library(name: "OSMatesSBOM", targets: ["OSMatesSBOM"]),
        // The API's reference, which only `osmates api-reference` and the tests build (ADR-0130).
        .library(name: "OSMatesAPI", targets: ["OSMatesAPI"]),
        .library(name: "OSMatesAudio", targets: ["OSMatesAudio"]),
        .library(name: "OSMatesVideo", targets: ["OSMatesVideo"]),
        // For the app only: no other process sends reports (ADR-0126).
        .library(name: "OSMatesReports", targets: ["OSMatesReports"]),
        // For the build tool osmates-sbom and the tests; no shipped target links it (ADR-0087).
        .library(name: "OSMatesThirdParty", targets: ["OSMatesThirdParty"]),
        // The fakes, and what the integration and UI tests read of the system's logs.
        .library(name: "OSMatesTesting", targets: ["OSMatesTesting"]),
        // For osmates-remoted only: no other program links SwiftNIO (ADR-0150).
        .library(name: "OSMatesRemote", targets: ["OSMatesRemote"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.104.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", exact: "1.28.0"),
        // X509 pulls swift-crypto's _CryptoExtras, which builds BoringSSL (ADR-0151).
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.9.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.4"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ],
    targets: [
        .target(name: "OSMatesDomain", dependencies: ["CMuslCrypt"]),
        // musl's SHA-512-crypt, unchanged, for an installer's password hashes (ADR-0156); it narrows a rounds count it
        // has range-checked.
        .target(name: "CMuslCrypt", cSettings: [.disableWarning("shorten-64-to-32")]),
        .target(name: "OSMatesApplication", dependencies: ["OSMatesDomain"]),
        // The one runner of the Mac's programs, for the adapters that start them.
        .target(name: "OSMatesProcess"),
        .target(name: "OSMatesContracts", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesXPC", dependencies: ["OSMatesApplication", "OSMatesContracts", "OSMatesDomain"]),
        .target(name: "OSMatesVmnet", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesEgress", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        // TLS through Network and Security; swift-certificates and swift-asn1 build the authority's certificates and
        // revocation list, which Security does not (ADR-0160 point 6).
        .target(
            name: "OSMatesCredentialProxy",
            dependencies: [
                "OSMatesApplication", "OSMatesDomain",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        .target(
            name: "OSMatesVirtualization",
            dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesGPU", "OSMatesScanout"]),
        .target(name: "OSMatesPlatform", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"]),
        .target(name: "OSMatesMCP", dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesDomain"]),
        .target(
            name: "OSMatesClients",
            dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesContracts", "OSMatesDomain", "OSMatesProcess"]),
        // ACP's JSON-RPC over MCP's own JSON values and messages (ADR-0200).
        .target(name: "OSMatesACP", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesMCP"]),
        .target(name: "OSMatesStorage", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"]),
        // swift-asn1 and swift-certificates read a boot loader's signatures; osmatesd, the one program that links
        // Images, carries them for its credential authority already (ADR-0160, ADR-0167).
        .target(
            name: "OSMatesImages",
            dependencies: [
                "OSMatesApplication", "OSMatesDomain", "OSMatesProcess",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        .target(name: "OSMatesGuestAgent", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(
            name: "OSMatesHypervisor",
            dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesGPU", "OSMatesScanout", "OSMatesTPM"]),
        .target(name: "OSMatesFUSE", dependencies: ["OSMatesDomain"]),
        .target(name: "OSMatesAccessories", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesTPM", dependencies: ["CLibTPMS"]),
        .target(name: "OSMatesSecurityKey", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        // The virtio GPU's protocol, and the virgl device over a renderer.
        .target(name: "OSMatesGPU", dependencies: ["OSMatesDomain"]),
        // An accelerated GPU's scanout on a Metal layer and its reads, which both engines show (ADR-0157).
        .target(name: "OSMatesScanout", dependencies: ["OSMatesGPU"]),
        // EGL on ANGLE's Metal back end and virglrenderer's callbacks, in C.
        .target(name: "OSMatesVirglBridge", dependencies: ["CVirgl"]),
        .target(name: "OSMatesVirgl", dependencies: ["OSMatesGPU", "OSMatesVirglBridge"]),
        .target(name: "OSMatesVision", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        // Foundation Models' on-device model and its tools, behind the MachineDrafter port (ADR-0201).
        .target(name: "OSMatesLanguageModel", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesPresentation", dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesSBOM"]),
        .target(
            name: "OSMatesInterface",
            dependencies: ["OSMatesApplication", "OSMatesDomain", "OSMatesPresentation", "OSMatesSBOM"],
            resources: [.process("Resources")]),
        .target(name: "OSMatesSSH", dependencies: ["OSMatesDomain"]),
        .target(name: "OSMatesSBOM", dependencies: ["OSMatesDomain"]),
        .target(name: "OSMatesAPI", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        // What runs on Core Audio's realtime threads, with function effects checked as errors: the SDK's realtime-safe
        // initializers are C and Objective-C only (ADR-0099).
        .target(
            name: "OSMatesAudioRealtime",
            cSettings: [.enableWarning("function-effects"), .treatWarning("function-effects", as: .error)],
            linkerSettings: [.linkedFramework("AVFAudio")]),
        .target(name: "OSMatesAudio", dependencies: ["OSMatesDomain", "OSMatesAudioRealtime"]),
        // A recording's video, which the worker hands both engines (ADR-0101 point 13), and a view's picture (ADR-0174).
        .target(name: "OSMatesVideo", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        .target(name: "OSMatesReports", dependencies: ["OSMatesApplication", "OSMatesDomain"]),
        // SwiftNIO on Network.framework and swift-certificates, for osmates-remoted only (ADR-0150, ADR-0151).
        .target(
            name: "OSMatesRemote",
            dependencies: [
                "OSMatesApplication", "OSMatesDomain", "OSMatesProcess",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]),
        .target(name: "OSMatesThirdParty", dependencies: ["OSMatesDomain", "OSMatesSBOM"]),
        // libtpms and OpenSSL's libcrypto, which scripts/build/build-libtpms.sh builds (ADR-0022).
        .binaryTarget(name: "CLibTPMS", path: "Frameworks/CLibTPMS.xcframework"),
        // virglrenderer and libepoxy; a bundle embeds ANGLE, the render server, the Vulkan loader and KosmicKrisp.
        .binaryTarget(name: "CVirgl", path: "Frameworks/CVirgl.xcframework"),
        .target(
            name: "OSMatesTesting",
            dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesDomain", "OSMatesGPU", "OSMatesScanout"]),
        // Helpers on Swift Testing, apart from OSMatesTesting: Xcode makes Testing unavailable to UI test bundles.
        .target(name: "OSMatesExpectations"),
        // Saves and restores a small machine's vCPUs and GIC across two processes with the engine's code (ADR-0064).
        // It imports OSMatesHypervisor for testing, so it builds in Debug; `make integration` signs it.
        .executableTarget(
            name: "OSMatesStateProbe", dependencies: ["OSMatesHypervisor"],
            exclude: ["OSMatesStateProbe.entitlements"]),
        // osmatesd's unpacker child, which ImageUnpackerTests run as its parent does (ADR-0090).
        .executableTarget(name: "OSMatesUnpackerProbe", dependencies: ["OSMatesImages"]),
        // A process in an app whose bundle AppSignatureTests replace (ADR-0093).
        .executableTarget(name: "OSMatesSignatureProbe", dependencies: ["OSMatesPlatform"]),

        .testTarget(
            name: "OSMatesDomainTests", dependencies: ["OSMatesDomain", "OSMatesTesting"],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesApplicationTests",
            dependencies: ["OSMatesApplication", "OSMatesExpectations", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesXPCTests",
            dependencies: [
                "OSMatesXPC", "OSMatesContracts", "OSMatesApplication", "OSMatesExpectations", "OSMatesMCP",
                "OSMatesTesting",
            ],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesMCPTests",
            dependencies: ["OSMatesMCP", "OSMatesApplication", "OSMatesExpectations", "OSMatesTesting"],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesClientsTests",
            dependencies: [
                "OSMatesClients", "OSMatesAPI", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations",
                "OSMatesTesting",
            ]),
        .testTarget(
            name: "OSMatesACPTests",
            dependencies: [
                "OSMatesACP", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesMCP",
                "OSMatesTesting",
            ]),
        .testTarget(
            name: "OSMatesStorageTests",
            dependencies: ["OSMatesStorage", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesPlatformTests",
            dependencies: [
                "OSMatesPlatform", "OSMatesApplication", "OSMatesClients", "OSMatesDomain", "OSMatesExpectations",
                "OSMatesMCP", "OSMatesProcess", "OSMatesSignatureProbe", "OSMatesTesting",
            ],
            resources: [.copy("Fixtures")]),
        .testTarget(name: "OSMatesProcessTests", dependencies: ["OSMatesProcess"]),
        .testTarget(
            name: "OSMatesImagesTests",
            dependencies: [
                "OSMatesImages", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting", "OSMatesUnpackerProbe",
            ],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesHypervisorTests",
            dependencies: [
                "OSMatesHypervisor", "OSMatesExpectations", "OSMatesGPU", "OSMatesScanout", "OSMatesTesting",
            ]),
        .testTarget(name: "OSMatesAccessoriesTests", dependencies: ["OSMatesAccessories", "OSMatesApplication"]),
        // The renderer's tests load ANGLE from Frameworks.
        .testTarget(
            name: "OSMatesGPUTests", dependencies: ["OSMatesGPU", "OSMatesVirgl", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesVirtualizationTests",
            dependencies: [
                "OSMatesVirtualization", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesGPU",
                "OSMatesScanout", "OSMatesTesting",
            ]),
        .testTarget(
            name: "OSMatesScanoutTests",
            dependencies: ["OSMatesScanout", "OSMatesExpectations", "OSMatesGPU", "OSMatesVirgl", "OSMatesTesting"]),
        .testTarget(name: "OSMatesVmnetTests", dependencies: ["OSMatesVmnet", "OSMatesDomain"]),
        .testTarget(
            name: "OSMatesEgressTests",
            dependencies: [
                "OSMatesEgress", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesTesting",
            ]),
        .testTarget(
            name: "OSMatesCredentialProxyTests",
            dependencies: [
                "OSMatesCredentialProxy", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        .testTarget(name: "OSMatesFUSETests", dependencies: ["OSMatesFUSE", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(name: "OSMatesTPMTests", dependencies: ["OSMatesTPM", "OSMatesExpectations", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesSecurityKeyTests",
            dependencies: [
                "OSMatesSecurityKey", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesTesting",
            ]),
        .testTarget(name: "OSMatesVisionTests", dependencies: ["OSMatesVision", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesLanguageModelTests",
            dependencies: ["OSMatesLanguageModel", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesPresentationTests",
            dependencies: [
                "OSMatesPresentation", "OSMatesApplication", "OSMatesClients", "OSMatesContracts", "OSMatesDomain",
                "OSMatesExpectations", "OSMatesInterface", "OSMatesMCP", "OSMatesSBOM", "OSMatesTesting",
            ]),
        // Its screenshot suites write PNGs only when OSMATES_SCREENSHOTS names a folder, as `make screenshots` does.
        .testTarget(
            name: "OSMatesInterfaceTests",
            dependencies: [
                "OSMatesInterface", "OSMatesDomain", "OSMatesExpectations", "OSMatesPresentation", "OSMatesSBOM",
                "OSMatesTesting",
            ]),
        .testTarget(
            name: "OSMatesGuestAgentTests",
            dependencies: ["OSMatesGuestAgent", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(name: "OSMatesTestingTests", dependencies: ["OSMatesTesting", "OSMatesExpectations"]),
        .testTarget(
            name: "OSMatesAPITests",
            dependencies: ["OSMatesAPI", "OSMatesApplication", "OSMatesClients", "OSMatesTesting"],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesAudioTests", dependencies: ["OSMatesAudio", "OSMatesAudioRealtime", "OSMatesDomain"]),
        .testTarget(
            name: "OSMatesVideoTests",
            dependencies: [
                "OSMatesVideo", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesTesting",
            ]),
        .testTarget(name: "OSMatesSSHTests", dependencies: ["OSMatesSSH", "OSMatesDomain"]),
        .testTarget(
            name: "OSMatesSBOMTests", dependencies: ["OSMatesSBOM", "OSMatesDomain"], resources: [.copy("Fixtures")]),
        .testTarget(
            name: "OSMatesRemoteTests",
            dependencies: [
                // The page's keys, commands and words are checked against the app's own.
                "OSMatesRemote", "OSMatesApplication", "OSMatesDomain", "OSMatesExpectations", "OSMatesInterface",
                "OSMatesMCP", "OSMatesPlatform", "OSMatesPresentation", "OSMatesTesting",
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        .testTarget(
            name: "OSMatesReportsTests",
            dependencies: ["OSMatesReports", "OSMatesApplication", "OSMatesDomain", "OSMatesTesting"]),
        .testTarget(
            name: "OSMatesThirdPartyTests", dependencies: ["OSMatesThirdParty", "OSMatesSBOM", "OSMatesDomain"],
            resources: [.copy("Fixtures")]),
        // Skipped unless OSMATES_APP points at a signed build; `make integration` sets it.
        // Fixtures are read by path so they can be edited between test executions.
        .testTarget(
            name: "OSMatesIntegrationTests",
            dependencies: [
                "OSMatesApplication", "OSMatesAudio", "OSMatesClients", "OSMatesDomain", "OSMatesImages",
                "OSMatesPlatform", "OSMatesReports", "OSMatesSBOM", "OSMatesStorage", "OSMatesTesting",
                "OSMatesThirdParty",
            ],
            exclude: ["Fixtures"]),
    ]
)
