import Foundation
import Testing

// OSMatesKit's targets, the edition and the programs reach the shared modules through OSMatesCore's one product, which
// lets any of them import any shared module. This keeps each to the ones it used before: an OSMatesKit module to its
// layer's, as the manifest did when they were its targets, and a program to the ones its target linked (ADR-0004,
// ADR-0220).
@Suite(.timeLimit(.minutes(1))) struct SharedModuleImportsTests {
    static let repository = DebugOnlySwitchTests.repository
    static let sources = repository.appending(path: "Packages/OSMatesKit/Sources", directoryHint: .isDirectory)

    // The shared modules each module of OSMatesKit may import; a module not named here imports none.
    static let allowed: [String: Set<String>] = [
        "OSMatesAccessories": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesACP": ["OSMatesApplication", "OSMatesDomain", "OSMatesMCP"],
        "OSMatesAudio": ["OSMatesDomain"],
        "OSMatesCredentialProxy": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesEgress": ["OSMatesApplication", "OSMatesDomain"],
        // Application for withDeadline, which value(of:within:) waits with.
        "OSMatesExpectations": ["OSMatesApplication"],
        "OSMatesFUSE": ["OSMatesDomain"],
        "OSMatesGPU": ["OSMatesDomain"],
        "OSMatesGuestAgent": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesHypervisor": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesImages": ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"],
        "OSMatesIntegrationSupport": ["OSMatesDomain"],
        "OSMatesInterface": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesLanguageModel": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesLaunchers": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesPresentation": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesRemote": ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"],
        "OSMatesReports": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesSBOM": ["OSMatesDomain"],
        "OSMatesScanout": ["OSMatesDomain"],
        "OSMatesSecurityKey": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesSignatureProbe": ["OSMatesPlatform"],
        "OSMatesStateProbe": ["OSMatesDomain"],
        // Process for HostTool's ChildProcess, Storage for PrivateMountPoint, which AttachedVolume mounts its image on.
        "OSMatesTesting": ["OSMatesAPI", "OSMatesApplication", "OSMatesDomain", "OSMatesProcess", "OSMatesStorage"],
        "OSMatesThirdParty": ["OSMatesDomain"],
        "OSMatesVideo": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesVirtualization": ["OSMatesApplication", "OSMatesDomain"],
    ]

    // The shared modules each program, the UI tests and the edition may import, by their sources' folder: the ones
    // their targets linked one by one, the UI tests' Application, which OSMatesTesting's API names, and their Storage,
    // for PrivateMountPoint.
    static let programs: [String: Set<String>] = [
        "OSMates": [
            "OSMatesApplication", "OSMatesClients", "OSMatesContracts", "OSMatesDomain", "OSMatesPlatform",
            "OSMatesSSH",
            "OSMatesStorage", "OSMatesXPC",
        ],
        "OSMatesWorker": [
            "OSMatesApplication", "OSMatesContracts", "OSMatesDomain", "OSMatesPlatform", "OSMatesStorage",
            "OSMatesVision",
            "OSMatesVmnet", "OSMatesXPC",
        ],
        "OSMatesDaemon": [
            "OSMatesApplication", "OSMatesClients", "OSMatesContracts", "OSMatesDomain", "OSMatesPlatform",
            "OSMatesStorage", "OSMatesVmnet", "OSMatesXPC",
        ],
        "OSMatesCLI": [
            "OSMatesAPI", "OSMatesApplication", "OSMatesClients", "OSMatesDomain", "OSMatesMCP", "OSMatesPlatform",
            "OSMatesSSH", "OSMatesVision", "OSMatesXPC",
        ],
        "OSMatesRemoteHelper": [
            "OSMatesApplication", "OSMatesContracts", "OSMatesDomain", "OSMatesMCP", "OSMatesPlatform", "OSMatesVision",
            "OSMatesXPC",
        ],
        "OSMatesSBOMTool": ["OSMatesDomain"],
        "OSMatesUITests": ["OSMatesApplication", "OSMatesDomain", "OSMatesStorage"],
        "OSMatesAppLauncher": [],
        "Packages/OSMatesEdition/Sources/OSMatesEdition": ["OSMatesApplication", "OSMatesDomain"],
    ]

    // A launcher is an app osmatesd signs ad hoc, which may load no framework of OSMates' team: it links the wire and
    // the host alone, which link nothing else of OSMates (ADR-0220, ADR-0249 point 12). Each folder's modules of OSMates.
    static let launcher: [String: Set<String>] = [
        "Packages/OSMatesKit/Sources/OSMatesSeamlessWire": [],
        "Packages/OSMatesKit/Sources/OSMatesSeamlessHost": ["OSMatesSeamlessWire"],
        "OSMatesAppLauncher": ["OSMatesSeamlessHost", "OSMatesSeamlessWire"],
    ]

    // OSMatesCore's targets, from its manifest.
    static func shared() throws -> Set<String> {
        let manifest = try String(
            contentsOf: repository.appending(path: "Packages/OSMatesCore/Package.swift"), encoding: .utf8)
        return Set(manifest.matches(of: /\.target\(\s*name: "([A-Za-z]+)"/).map { String($0.output.1) })
    }

    // The modules a Swift file imports, with any attribute or access level before the import.
    static func imports(of text: String) -> Set<String> {
        let line =
            #/
            \s* (?: @[A-Za-z_]+ (?: \( [^)]* \) )? \s+ )*
            (?: (?: public | package | internal | private | fileprivate ) \s+ )?
            import \s+ (?: (?: struct | class | enum | protocol | func | var | let | typealias ) \s+ )?
            ( [A-Za-z_][A-Za-z0-9_]* ) .*
            /#
        return Set(text.split(separator: "\n").compactMap { $0.wholeMatch(of: line).map { String($0.output.1) } })
    }

    static func swiftFiles(in folder: URL) -> [URL] {
        FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
    }

    @Test func eachModuleImportsTheSharedModulesItsLayerUses() throws {
        let shared = try Self.shared()
        #expect(shared.contains("OSMatesDomain") && shared.count >= 14, "\(shared)")
        let modules = try FileManager.default.contentsOfDirectory(atPath: Self.sources.path)
            .filter { !$0.hasPrefix(".") }
        #expect(Set(Self.allowed.keys).isSubset(of: Set(modules)), "a module named here is in OSMatesKit")
        #expect(shared.isDisjoint(with: modules), "a shared module is OSMatesCore's alone")
        var scanned = 0
        for module in modules {
            for file in Self.swiftFiles(in: Self.sources.appending(path: module, directoryHint: .isDirectory)) {
                scanned += 1
                let imported = Self.imports(of: try String(contentsOf: file, encoding: .utf8)).intersection(shared)
                let outside = imported.subtracting(Self.allowed[module] ?? [])
                #expect(outside.isEmpty, "\(module)/\(file.lastPathComponent) imports \(outside.sorted())")
            }
        }
        #expect(scanned > 300, "the scan found the sources")
    }

    @Test func eachProgramImportsTheSharedModulesItsTargetLinked() throws {
        let shared = try Self.shared()
        var scanned = 0
        for (folder, allowed) in Self.programs {
            #expect(allowed.isSubset(of: shared), "\(folder) names a module OSMatesCore does not hold")
            let files = Self.swiftFiles(in: Self.repository.appending(path: folder, directoryHint: .isDirectory))
            #expect(!files.isEmpty, "\(folder) has Swift sources")
            for file in files {
                scanned += 1
                let imported = Self.imports(of: try String(contentsOf: file, encoding: .utf8)).intersection(shared)
                let outside = imported.subtracting(allowed)
                #expect(outside.isEmpty, "\(folder)/\(file.lastPathComponent) imports \(outside.sorted())")
            }
        }
        #expect(scanned > 150, "the scan found the programs' sources")
    }

    @Test func theLauncherReachesNoModuleOfOSMatesButTheWireAndTheHost() throws {
        for (folder, allowed) in Self.launcher {
            let files = Self.swiftFiles(in: Self.repository.appending(path: folder, directoryHint: .isDirectory))
            #expect(!files.isEmpty, "\(folder) has Swift sources")
            for file in files {
                let outside = Self.imports(of: try String(contentsOf: file, encoding: .utf8))
                    .filter { $0.hasPrefix("OSMates") || ["CLibTPMS", "CMuslCrypt", "CVirgl"].contains($0) }
                    .subtracting(allowed)
                #expect(outside.isEmpty, "\(folder)/\(file.lastPathComponent) imports \(outside.sorted())")
            }
        }
        let manifest = try String(
            contentsOf: Self.repository.appending(path: "Packages/OSMatesKit/Package.swift"), encoding: .utf8)
        #expect(manifest.contains(#".target(name: "OSMatesSeamlessWire"),"#))
        #expect(manifest.contains(#".target(name: "OSMatesSeamlessHost", dependencies: ["OSMatesSeamlessWire"]),"#))
        let project = try String(
            contentsOf: Self.repository.appending(path: "OSMates.xcodeproj/project.pbxproj"), encoding: .utf8)
        let target = try #require(
            project.firstMatch(of: /\/\* OSMatesAppLauncher \*\/ = \{\s*isa = PBXNativeTarget;(?<body>[^}]*)\};/))
        let products = try #require(target.body.firstMatch(of: /packageProductDependencies = \((?<list>[^)]*)\);/))
        let names = products.list.matches(of: /\/\* ([A-Za-z]+) \*\//).map { String($0.output.1) }
        #expect(names == ["OSMatesSeamlessHost", "OSMatesSeamlessWire"], "the launcher's target links \(names)")
        // A Debug build's program would load the code from `OSMates App.debug.dylib`, which keeps OSMates' team ID after
        // osmatesd signs the launcher ad hoc, so macOS refuses it at launch.
        let settings = project.components(separatedBy: "isa = XCBuildConfiguration;")
            .map { $0.components(separatedBy: "name = ").first ?? "" }
            .filter { $0.contains("PRODUCT_MODULE_NAME = OSMatesAppLauncher;") }
        #expect(settings.count == 2, "the launcher's Debug and Release settings")
        #expect(settings.allSatisfy { $0.contains("ENABLE_DEBUG_DYLIB = NO;") }, "the launcher builds one program")
    }

    @Test func readsImportsAsSwiftWritesThem() {
        let text = """
            import Foundation
            @testable import OSMatesDomain
            public import OSMatesApplication
            @preconcurrency internal import OSMatesMCP
            import struct OSMatesAPI.APIReference
            // import OSMatesVision
            let text = "import OSMatesSSH"
            """
        #expect(
            Self.imports(of: text) == [
                "Foundation", "OSMatesDomain", "OSMatesApplication", "OSMatesMCP", "OSMatesAPI",
            ])
    }
}
