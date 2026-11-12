import Foundation
import Testing

// ADR-0193 point 11: the Secure Boot switch for Windows clones is a Debug build's alone. Release builds define no
// DEBUG, and every line of the switch lies inside `#if DEBUG`, so a Release build compiles none of it.
@Suite struct DebugOnlySwitchTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // The names only the switch's code has.
    static let names = ["DeveloperSecureBoot", "setDeveloperSecureBoot", "setSecureBootEnable", "secureBootEnable"]
    // Every product's sources.
    static let folders = [
        "Packages/OSMatesKit/Sources", "OSMates", "OSMatesCLI", "OSMatesDaemon", "OSMatesWorker", "OSMatesRemoteHelper",
    ]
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
        let package = try String(
            contentsOf: Self.repository.appending(path: "Packages/OSMatesKit/Package.swift"), encoding: .utf8)
        #expect(!package.contains("define(\"DEBUG\""), "SwiftPM defines DEBUG in debug builds alone")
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
        let pattern = try Regex("\\b(" + Self.names.joined(separator: "|") + ")\\b")
        var found = 0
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
                    #expect(entry.debugOnly, "\(file.path):\(entry.number) is in Release builds: \(entry.line)")
                }
            }
        }
        #expect(found >= 8, "the scan found the switch")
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
