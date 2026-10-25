import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// Signatures read from this Mac's own programs (ADR-0077 point 2).
@Suite(.timeLimit(.minutes(1))) struct SystemCodeIdentityTests {
    let processes = SystemProcessMonitor()
    var identity: SystemCodeIdentity {
        SystemCodeIdentity(processes: processes, commandLineIdentifier: "com.osmates.OSMates.CLI")
    }

    func child(_ path: String = "/bin/sleep") throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = ["30"]
        try process.run()
        return process
    }

    @Test func readsItsOwnSignature() throws {
        let own = try #require(processes.owner(getpid()))
        let signature = try #require(identity.signature(of: own))
        #expect(!signature.executable.isEmpty)
    }

    @Test func marksPartsOfMacOS() throws {
        let sleep = try child()
        defer { sleep.terminate() }
        let owner = try #require(processes.owner(sleep.processIdentifier))
        let signature = try #require(identity.signature(of: owner))
        #expect(signature.isPlatform && signature.isApple)
    }

    @Test func keysAdHocCodeByCDHash() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-adhoc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "true")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: copy.path)
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", copy.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()

        let signature = try identity.signature(ofExecutable: copy.path)
        let client = AgentClient(signature: signature)

        #expect(signature.isAdHoc && !signature.isPlatform)
        #expect(client.kind == .adHoc && client.key.hasPrefix("cdhash:") && client.name == "true")
    }

    @Test func namesAnAppByItsBundle() throws {
        let signature = try identity.signature(
            ofExecutable: "/System/Applications/Calculator.app/Contents/MacOS/Calculator")
        #expect(signature.bundleName == "Calculator")
    }

    @Test func staticIdentityMatchesTheRunningOne() throws {
        let sleep = try child()
        defer { sleep.terminate() }
        let owner = try #require(processes.owner(sleep.processIdentifier))
        let running = try #require(identity.signature(of: owner))
        let file = try identity.signature(ofExecutable: "/bin/sleep")
        #expect(running.designatedRequirement == file.designatedRequirement)
        #expect(running.designatedRequirement != nil)
    }

    @Test func refusesAReusedIdentifier() throws {
        let sleep = try child()
        defer { sleep.terminate() }
        let owner = try #require(processes.owner(sleep.processIdentifier))
        let other = MachineOwner(
            processIdentifier: owner.processIdentifier, startedAt: owner.startedAt.addingTimeInterval(-60))
        #expect(identity.signature(of: other) == nil)
        #expect(!identity.isCommandLineTool(other))
    }

    // The requirement names OSMates' team, which only a signed build has; the test runner is signed ad hoc, so here
    // nothing satisfies it.
    @Test func anotherProgramIsNotTheCommandLineTool() throws {
        let sleep = try child()
        defer { sleep.terminate() }
        #expect(!identity.isCommandLineTool(try #require(processes.owner(sleep.processIdentifier))))
    }
}
