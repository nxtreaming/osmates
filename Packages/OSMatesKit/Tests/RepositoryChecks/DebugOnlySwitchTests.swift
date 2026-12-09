import Foundation
import Testing

// ADR-0193 point 11 and its Windows amendment: a Release build compiles none of the Windows clones' Secure Boot switch,
// nor the 3D driver it leaves to the guest, nor the worker's Direct3D 12 switch.
@Suite(.timeLimit(.minutes(1))) struct DebugOnlySwitchTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // The names only the switches' code has.
    static let names = [
        "DeveloperSecureBoot", "setDeveloperSecureBoot", "setSecureBootEnable", "secureBootEnable",
        "keepsOwnGraphicsDriver", "ownGraphicsDriver", "DeveloperDirect3D12",
    ]
    // Every product's sources.
    static let folders = [
        "Packages/OSMatesCore/Sources", "Packages/OSMatesKit/Sources", "OSMates", "OSMatesCLI", "OSMatesDaemon",
        "OSMatesWorker", "OSMatesRemoteHelper", "OSMatesAppLauncher",
    ]
    static let manifests = ["Packages/OSMatesCore/Package.swift", "Packages/OSMatesKit/Package.swift"]
    static let compilationSettings = ["SWIFT_ACTIVE_COMPILATION_CONDITIONS", "OTHER_SWIFT_FLAGS", "GCC_PREPROCESSOR"]

    // Each build configuration's settings in the project, by its name.
    static func configurations(in project: String) -> [(name: String, settings: String)] {
        project.components(separatedBy: "isa = XCBuildConfiguration;").dropFirst().compactMap { block in
            guard let end = block.range(of: "\n\t\t};") else { return nil }
            let body = block[..<end.lowerBound]
            guard let name = body.split(separator: "\n").last(where: { $0.contains("name = ") }) else { return nil }
            let value = name.replacingOccurrences(of: "name = ", with: "").trimmingCharacters(in: .whitespaces)
            return (String(value.dropLast()), String(body))
        }
    }

    // The settings that set what `#if` sees, of a configuration's text.
    static func conditions(_ settings: String) -> [String] {
        settings.split(separator: "\n").map(String.init).filter { line in
            compilationSettings.contains { line.contains($0) }
        }
    }

    @Test func releaseBuildsDefineNoDebug() throws {
        let project = try String(
            contentsOf: Self.repository.appending(path: "OSMates.xcodeproj/project.pbxproj"), encoding: .utf8)
        let configurations = Self.configurations(in: project)
        let releases = configurations.filter { $0.name == "Release" }
        #expect(!releases.isEmpty && releases.count == configurations.filter { $0.name == "Debug" }.count)
        for release in releases {
            #expect(!Self.conditions(release.settings).contains { $0.contains("DEBUG") }, "\(release.settings)")
        }
        #expect(
            configurations.contains {
                $0.name == "Debug" && Self.conditions($0.settings).contains { $0.contains("DEBUG") }
            },
            "the project's Debug configuration defines it, so the check reads the right lines")
        let shared = try String(contentsOf: Self.repository.appending(path: "Configs/Shared.xcconfig"), encoding: .utf8)
        #expect(!Self.conditions(shared).contains { $0.contains("DEBUG") })
        for manifest in Self.manifests {
            let package = try String(contentsOf: Self.repository.appending(path: manifest), encoding: .utf8)
            #expect(!package.contains("define(\"DEBUG\""), "\(manifest): SwiftPM defines DEBUG in debug builds alone")
        }
    }

    // Lines of a Swift file inside `#if DEBUG`, not its `#else`.
    static func debugOnlyLines(_ text: String) -> [(number: Int, line: String, debugOnly: Bool)] {
        var stack: [Bool] = []
        return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                stack.append(trimmed == "#if DEBUG")
            } else if trimmed.hasPrefix("#elseif "), !stack.isEmpty {
                stack[stack.count - 1] = false
            } else if trimmed == "#else", !stack.isEmpty {
                stack[stack.count - 1] = false
            } else if trimmed == "#endif", !stack.isEmpty {
                stack.removeLast()
            }
            return (index + 1, String(line), stack.contains(true))
        }
    }

    @Test func theSwitchIsInDebugBuildsAlone() throws {
        // Unicode boundaries take none at a dot between letters, as in `DeveloperSecureBoot.isSwitch`.
        let pattern = try Regex("\\b(" + Self.names.joined(separator: "|") + ")\\b").wordBoundaryKind(.simple)
        var found = 0
        var named: Set<String> = []
        for folder in Self.folders {
            let root = Self.repository.appending(path: folder)
            let files =
                FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                guard text.contains(pattern) else { continue }
                for entry in Self.debugOnlyLines(text) where entry.line.contains(pattern) {
                    found += 1
                    named.formUnion(entry.line.matches(of: pattern).map { String(entry.line[$0.range]) })
                    #expect(entry.debugOnly, "\(file.path):\(entry.number) is in Release builds: \(entry.line)")
                }
            }
        }
        #expect(found >= 15, "the scan found the switch")
        #expect(named == Set(Self.names), "each name is used")
    }

    // release.sh's check of a Release app, whose programs here are text.
    static func checkRelease(carrying names: [String: String]) throws -> ReleaseNotesTests.Outcome {
        let folder = try ReleaseNotesTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for program in ReleaseReportsTests.programs {
            let file = folder.appending(path: program)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(("$s13OSMatesDomain" + (names[program] ?? "")).utf8).write(to: file)
        }
        return try ReleaseNotesTests.release("check_debug_switches \"$OUT/OSMates.app\"", in: folder)
    }

    @Test func aReleaseWithoutTheSwitchesPasses() throws {
        let outcome = try Self.checkRelease(carrying: [:])
        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test(arguments: ReleaseReportsTests.programs, ["19DeveloperSecureBootO", "DeveloperDirect3D12"])
    func aReleaseThatCarriesASwitchIsRefused(_ program: String, _ name: String) throws {
        let outcome = try Self.checkRelease(carrying: [program: " $s13OSMatesDomain" + name])
        #expect(outcome.status == 1 && outcome.error.contains("only a Debug build has"), "\(outcome.error)")
    }

    @Test func readsConditionsAsSwiftDoes() {
        let lines = Self.debugOnlyLines(
            "a\n#if DEBUG\nb\n    #if os(macOS)\nc\n    #endif\n#else\nd\n#endif\n#if canImport(X)\ne\n#endif")
        #expect(
            lines.filter { $0.debugOnly }.map { $0.line.trimmingCharacters(in: .whitespaces) } == [
                "#if DEBUG", "b", "#if os(macOS)", "c", "#endif",
            ])
    }
}
