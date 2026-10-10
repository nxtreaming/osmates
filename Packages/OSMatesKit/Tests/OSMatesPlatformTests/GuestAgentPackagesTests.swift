import CryptoKit
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

@Suite struct GuestAgentPackagesTests {
    let resources: URL

    init() throws {
        resources = FileManager.default.temporaryDirectory.appending(path: "osmates-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: resources.appending(path: "MacGuestTools"), withIntermediateDirectories: true)
    }

    func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func writeAgent(
        _ system: String, _ file: String, _ contents: String, build: String = String(repeating: "a", count: 64)
    )
        throws -> String
    {
        let data = Data(contents.utf8)
        try data.write(to: resources.appending(path: file))
        return entry(system, file, sha256: sha256(data), build: build)
    }

    func entry(
        _ system: String, _ file: String, sha256: String, build: String = String(repeating: "a", count: 64)
    ) -> String {
        """
        {"system": "\(system)", "architecture": "aarch64", "version": "0.2.0", "file": "\(file)", \
        "sha256": "\(sha256)", "agentSHA256": "\(build)"}
        """
    }

    func writeManifest(_ entries: [String]) throws {
        try Data("{\"agents\": [\(entries.joined(separator: ", "))]}".utf8)
            .write(to: resources.appending(path: GuestAgentManifest.fileName))
    }

    @Test func readsTheAgentsIntoMemory() throws {
        defer { try? FileManager.default.removeItem(at: resources) }
        let packageBuild = String(repeating: "b", count: 64)
        try writeManifest([
            try writeAgent("linux", "osmates-agent-linux-arm64", "linux agent"),
            try writeAgent("windows", "osmates-agent-windows-arm64.exe", "windows agent"),
            try writeAgent("macOS", "MacGuestTools/OSMates Agent.pkg", "package", build: packageBuild),
        ])

        let packages = try GuestAgentPackages.load(from: resources)
        try FileManager.default.removeItem(at: resources.appending(path: "osmates-agent-linux-arm64"))

        #expect(packages.map(\.system) == [.linux, .windows, .macOS])
        #expect(packages[0].payload == Data("linux agent".utf8))
        #expect(packages[0].payloadSHA256 == sha256(Data("linux agent".utf8)))
        #expect(packages[2].agentBuild == (try GuestAgentBuild(packageBuild)))
        #expect(packages[2].description == "0.2.0 (bbbbbbbb)")
    }

    @Test func refusesAPayloadWhoseDigestDiffers() throws {
        defer { try? FileManager.default.removeItem(at: resources) }
        try writeManifest([try writeAgent("linux", "osmates-agent-linux-arm64", "linux agent")])
        try Data("another agent".utf8).write(to: resources.appending(path: "osmates-agent-linux-arm64"))

        #expect {
            try GuestAgentPackages.load(from: resources)
        } throws: { error in
            guard case .digestMismatch(let path, _, let actual) = error as? GuestAgentPackageError else { return false }
            return path.hasSuffix("osmates-agent-linux-arm64") && actual == sha256(Data("another agent".utf8))
        }
    }

    @Test func refusesAManifestItCannotTrust() throws {
        defer { try? FileManager.default.removeItem(at: resources) }

        try writeManifest([try writeAgent("plan9", "osmates-agent-linux-arm64", "agent")])
        #expect {
            try GuestAgentPackages.load(from: resources)
        } throws: { error in
            if case .unreadable = error as? GuestAgentPackageError { true } else { false }
        }

        try writeManifest([entry("linux", "../osmates-agent-linux-arm64", sha256: sha256(Data("agent".utf8)))])
        #expect(throws: GuestAgentManifestError.invalidFile("../osmates-agent-linux-arm64")) {
            try GuestAgentPackages.load(from: resources)
        }

        try writeManifest([
            try writeAgent("linux", "osmates-agent-linux-arm64", "agent"),
            try writeAgent("linux", "osmates-agent-windows-arm64.exe", "agent"),
        ])
        #expect(throws: GuestAgentManifestError.duplicateSystem(.linux)) {
            try GuestAgentPackages.load(from: resources)
        }
    }

    @Test func refusesAnAgentLargerThanAnUpdate() throws {
        defer { try? FileManager.default.removeItem(at: resources) }
        let file = resources.appending(path: "osmates-agent-linux-arm64")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(GuestAgentPackage.maximumPayload + 1))
        try handle.close()
        try writeManifest([entry("linux", "osmates-agent-linux-arm64", sha256: String(repeating: "0", count: 64))])

        #expect(throws: GuestAgentPackageError.tooLarge(file.path, size: GuestAgentPackage.maximumPayload + 1)) {
            try GuestAgentPackages.load(from: resources)
        }
    }

    @Test func refusesAMissingManifest() {
        defer { try? FileManager.default.removeItem(at: resources) }

        #expect {
            try GuestAgentPackages.load(from: resources)
        } throws: { error in
            if case .unreadable(let path, _) = error as? GuestAgentPackageError {
                path.hasSuffix(GuestAgentManifest.fileName)
            } else {
                false
            }
        }
    }
}
