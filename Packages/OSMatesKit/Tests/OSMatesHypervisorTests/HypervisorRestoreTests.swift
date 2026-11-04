import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// A saved state the machine cannot take is refused as notRestored before anything is built, so that osmatesd boots
// the reverted disk instead (ADR-0079).
@Suite(.timeLimit(.minutes(1))) struct HypervisorRestoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "HypervisorRestoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func machine(cpuCount: Int, engineRevision: String? = nil, processor: ProcessorModel? = .standard) throws
        -> HypervisorMachine
    {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let firmware = folder.appending(path: "firmware.fd")
        try Data("firmware".utf8).write(to: firmware)
        let boot = FirmwareBoot(code: firmware, variables: folder.appending(path: "nvram.bin"), processor: processor)
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: cpuCount, memorySize: 64 << 20, boot: .firmware(boot), disks: [],
            guestSystem: .windows)
        return try HypervisorMachine(
            spec: spec, boot: boot, powerSource: HypervisorEngine.PowerSource(battery: { nil }, onChange: { _ in }),
            diskImages: FakeDiskImageCopier(), serialPortID: DeviceIdentifiers.serialPort,
            consoleLogs: FakeConsoleLogs(), engineRevision: engineRevision)
    }

    func reason(_ restore: () async throws -> Void) async -> String? {
        do {
            try await restore()
        } catch MachineRestoreFailure.notRestored(let reason) {
            return reason
        } catch {
            Issue.record("expected notRestored, got \(error)")
        }
        return nil
    }

    @Test func aStateOfAnotherShapeIsNotRestored() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try machine(cpuCount: 1)
        let files = SavedStateFiles(url: folder)
        var state = SavedStates.state(cpuCount: 2)
        state.machine = MachineState.Machine(
            shape: MachineState.Shape(
                cpuCount: 2, memorySize: 64 << 20, disks: [], discDrives: 0, hasDisplay: false, macAddress: nil,
                hasTPM: false,
                hasGenerationCounter: false, firmware: Data(SHA256.hash(data: Data("firmware".utf8)))),
            devices: [], display: nil, generation: nil)
        try state.write(to: files.machineState)

        let read = ReadMark()
        let reason = await reason { _ = try await machine.restore(from: files, detached: false) { read.mark() } }

        #expect(reason?.contains("vCPUs") == true, "\(reason ?? "")")
        #expect(!read.isMarked, "a suspension's folder stays for a later start or a discard")
    }

    // Before 1.0 another engine's state is another format, whatever it decodes to (ADR-0093 point 12).
    @Test func aStateAnotherEngineRevisionSavedIsNotRestored() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try machine(cpuCount: 1, engineRevision: "r2")
        let files = SavedStateFiles(url: folder)
        var state = SavedStates.state(cpuCount: 1)
        state.engineRevision = "r1"
        try state.write(to: files.machineState)

        let read = ReadMark()
        let reason = await reason { _ = try await machine.restore(from: files, detached: false) { read.mark() } }

        #expect(reason?.contains("engine revision r1") == true && reason?.contains("engine revision r2") == true)
        #expect(!read.isMarked)
    }

    @Test func aStateItCannotReadIsNotRestored() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try machine(cpuCount: 1)

        #expect(
            await reason { _ = try await machine.restore(from: SavedStateFiles(url: folder), detached: false) {} }
                != nil)
    }

    // Behind the supervisor's check, before any vCPU: a restore fails as a start does, not as notRestored (ADR-0096).
    @Test func aMachineWithoutAProcessorNeitherStartsNorRestores() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try machine(cpuCount: 1, processor: nil)
        await #expect(throws: VirtualMachineSpecError.noProcessor) { try await machine.start() }

        let files = SavedStateFiles(url: folder)
        var state = SavedStates.state(cpuCount: 1)
        state.machine = MachineState.Machine(
            shape: MachineState.Shape(
                cpuCount: 1, memorySize: 64 << 20, disks: [], discDrives: 0, hasDisplay: false, macAddress: nil,
                hasTPM: false,
                hasGenerationCounter: false, firmware: Data(SHA256.hash(data: Data("firmware".utf8)))),
            devices: [], display: nil, generation: nil)
        try state.write(to: files.machineState)
        let read = ReadMark()

        await #expect(throws: VirtualMachineSpecError.noProcessor) {
            _ = try await machine.restore(from: files, detached: false) { read.mark() }
        }
        #expect(!read.isMarked)
    }
}

final class ReadMark: Sendable {
    private let marked = Mutex(false)

    func mark() {
        marked.withLock { $0 = true }
    }

    var isMarked: Bool {
        marked.withLock { $0 }
    }
}
