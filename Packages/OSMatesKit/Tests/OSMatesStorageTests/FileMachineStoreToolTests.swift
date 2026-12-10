import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess
import OSMatesTesting
import Testing

@testable import OSMatesStorage

// A script in the place of ssh-keygen, hdiutil or diskutil: what the library's rule recognizes stays its own error, and
// any other failure keeps the tool's command, exit status and words (ADR-0244).
extension FileMachineStoreTests {
    func failingTool(_ name: String, saying said: String, status: Int32 = 1) throws -> URL {
        let tool = root.appending(path: name)
        try Data("#!/bin/sh\necho '\(said)' >&2\nexit \(status)\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return tool
    }

    @Test func aKeySSHKeygenCannotMakeKeepsItsWords() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        var tooled = store
        let keygen = try failingTool("ssh-keygen", saying: "Saving key failed: Operation not permitted")
        tooled.tools.sshKeygen = keygen.path

        let identity = bundle.sshIdentity.path
        let failure = ToolFailure(
            command: ToolFailure.command(
                [keygen.path, "-q", "-t", "ed25519", "-N", "", "-C", "osmates dev", "-f", identity]),
            end: .exited(1), said: "Saving key failed: Operation not permitted")
        await #expect(throws: StorageError.writeFailed(identity, failure.description)) {
            _ = try await tooled.sshKey(for: configuration.id, name: "dev")
        }
    }

    @Test func aPublicKeySSHKeygenCannotDeriveKeepsItsWords() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        _ = try await store.sshKey(for: configuration.id, name: "dev")
        try FileManager.default.removeItem(at: bundle.sshIdentity.appendingPathExtension("pub"))
        var tooled = store
        let keygen = try failingTool("ssh-keygen", saying: "Load key: invalid format", status: 255)
        tooled.tools.sshKeygen = keygen.path

        let identity = bundle.sshIdentity.path
        let failure = ToolFailure(
            command: ToolFailure.command([keygen.path, "-y", "-f", identity]), end: .exited(255),
            said: "Load key: invalid format")
        await #expect(throws: StorageError.writeFailed(identity, failure.description)) {
            _ = try await tooled.sshKey(for: configuration.id, name: "dev")
        }
    }

    @Test func anAgentDiscHdiutilCannotWriteFailsWithItsWords() async throws {
        var (tooled, _) = try importingStore()
        let hdiutil = try failingTool("hdiutil", saying: "hdiutil: makehybrid: failed - No space left on device")
        tooled.tools.hdiutil = hdiutil.path
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows

        let staging = tooled.stagingBundle(for: machine.id)
        await #expect {
            try await tooled.stageInstalledByHand(machine, firmware: nil)
        } throws: { error in
            guard case StorageError.writeFailed(let path, let reason) = error else { return false }
            return path == staging.url.path && reason.hasPrefix("\(hdiutil.path) makehybrid -ov -iso -joliet ")
                && reason.hasSuffix(" exited with status 1: hdiutil: makehybrid: failed - No space left on device")
        }

        let saved = root.appending(path: "OSMates Preparation.iso")
        FileManager.default.createFile(atPath: saved.path, contents: nil)
        let file = try FileHandle(forUpdating: saved)
        defer { try? file.close() }
        await #expect {
            try await tooled.writeAgentDisc(into: file)
        } throws: { error in
            guard case StorageError.writeFailed(let name, let reason) = error else { return false }
            return name == AgentDisc.defaultSaveName && reason.hasPrefix("\(hdiutil.path) makehybrid ")
                && reason.hasSuffix(" exited with status 1: hdiutil: makehybrid: failed - No space left on device")
        }
    }

    // Windows media whose volume diskutil cannot attach, with what diskutil said.
    func stageWindows(attaching said: String) async throws -> (MachineBundle, any Error) {
        let variables = root.appending(path: "variables.fd")
        try Self.blankVariables().write(to: variables)
        let firmware = UEFIFirmware(code: baseImage, variables: variables, version: "1")
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows
        var tooled = store
        tooled.tools.diskutil = try failingTool("diskutil", saying: said).path
        try await tooled.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "win", image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        let media = root.appending(path: "Win11_Arm64.iso")
        try Data("not looked at".utf8).write(to: media)
        let staging = tooled.stagingBundle(for: machine.id)
        try await tooled.receive(
            HandedFile(handle: FileHandle(forReadingFrom: media), name: "Win11_Arm64.iso"),
            at: staging.installationMedia
        ) { _, _ in }

        do {
            _ = try await tooled.stageWindows(
                machine, firmware: firmware,
                answerFile: WindowsAnswerFile(
                    computerName: "WIN", user: "me", password: "secret", scale: 2, setup: Self.windowsSetup),
                clock: RealTimeClockOffset(seconds: 0))
        } catch {
            return (staging, error)
        }
        Issue.record("the staging did not fail")
        return (staging, CancellationError())
    }

    @Test func mediaDiskutilMountsNoVolumeFromIsTheWrongFile() async throws {
        let (_, error) = try await stageWindows(attaching: "Error: Failed to mount the volume")
        #expect(error as? WindowsMediaProblem == .notUDF)
    }

    @Test func mediaDiskutilCannotAttachForAnotherReasonKeepsItsWords() async throws {
        let (staging, error) = try await stageWindows(attaching: "Error: Resource temporarily unavailable")
        guard case StorageError.writeFailed(let path, let reason) = error else {
            Issue.record("\(error)")
            return
        }
        #expect(path == staging.url.path)
        #expect(reason.hasPrefix("\(root.appending(path: "diskutil").path) image attach --plist --readOnly "))
        #expect(reason.hasSuffix(" exited with status 1: Error: Resource temporarily unavailable"))
    }
}
