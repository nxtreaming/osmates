import Foundation
import Testing

// OSMatesKit's targets reach the shared modules through OSMatesCore's one product, which lets any of them import any
// shared module. This keeps each to the ones its layer uses, as the manifest did when they were its targets (ADR-0004,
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
        "OSMatesFUSE": ["OSMatesDomain"],
        "OSMatesGPU": ["OSMatesDomain"],
        "OSMatesGuestAgent": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesHypervisor": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesImages": ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"],
        "OSMatesInterface": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesLanguageModel": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesPresentation": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesRemote": ["OSMatesApplication", "OSMatesDomain", "OSMatesProcess"],
        "OSMatesReports": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesSBOM": ["OSMatesDomain"],
        "OSMatesSecurityKey": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesSignatureProbe": ["OSMatesPlatform"],
        "OSMatesStateProbe": ["OSMatesDomain"],
        "OSMatesTesting": ["OSMatesAPI", "OSMatesApplication", "OSMatesDomain"],
        "OSMatesThirdParty": ["OSMatesDomain"],
        "OSMatesVideo": ["OSMatesApplication", "OSMatesDomain"],
        "OSMatesVirtualization": ["OSMatesApplication", "OSMatesDomain"],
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

    @Test func eachModuleImportsTheSharedModulesItsLayerUses() throws {
        let shared = try Self.shared()
        #expect(shared.contains("OSMatesDomain") && shared.count >= 14, "\(shared)")
        let modules = try FileManager.default.contentsOfDirectory(atPath: Self.sources.path)
            .filter { !$0.hasPrefix(".") }
        #expect(Set(Self.allowed.keys).isSubset(of: Set(modules)), "a module named here is in OSMatesKit")
        #expect(shared.isDisjoint(with: modules), "a shared module is OSMatesCore's alone")
        var scanned = 0
        for module in modules {
            let folder = Self.sources.appending(path: module, directoryHint: .isDirectory)
            let files =
                FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                scanned += 1
                let imported = Self.imports(of: try String(contentsOf: file, encoding: .utf8)).intersection(shared)
                let outside = imported.subtracting(Self.allowed[module] ?? [])
                #expect(outside.isEmpty, "\(module)/\(file.lastPathComponent) imports \(outside.sorted())")
            }
        }
        #expect(scanned > 300, "the scan found the sources")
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
