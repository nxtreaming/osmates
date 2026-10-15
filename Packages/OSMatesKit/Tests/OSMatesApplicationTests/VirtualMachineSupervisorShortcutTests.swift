import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// How Command reaches a Windows or Linux guest from its window, set as clipboard sharing is (ADR-0045, ADR-0054).
extension VirtualMachineSupervisorTests {
    @Test func shortcutsChangeGoesToTheWorkerThenTheLibrary() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        #expect(machine.shortcuts == nil, "nothing writes it at create")
        try await run(machine, in: supervisor)

        control.settingRefusal = .controlFailed("the worker is busy")
        await #expect(throws: ServiceError.controlFailed("the worker is busy")) {
            _ = try await supervisor.change(.shortcuts(.pc), of: machine.name)
        }
        #expect(try await library.machine(named: machine.name).shortcuts == nil, "the record is as it was")

        let info = try await supervisor.change(.shortcuts(.pc), of: machine.name)

        #expect(control.appliedChanges == [.shortcuts(.pc)])
        #expect(try await library.machine(named: machine.name).shortcuts == .pc)
        #expect(info.configuration?.shortcuts == .pc)
    }

    @Test func shortcutsChangeOfAStoppedMachineIsRecorded() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)

        _ = try await supervisor.change(.shortcuts(.pc), of: machine.name)
        _ = try await supervisor.change(.shortcuts(.mac), of: machine.id.description)

        #expect(control.appliedChanges.isEmpty)
        #expect(try await library.machine(named: machine.name).shortcuts == .mac)
    }

    @Test func shortcutsChangeIsRefusedForMacOS() async throws {
        let supervisor = makeSupervisor()
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/m/disk.img"))], display: DisplaySpec(width: 1920, height: 1200),
            guestSystem: .macOS)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(throws: ServiceError.shortcutsNotOnThisGuest("macOS machines get the Mac's keys as they are.")) {
            _ = try await supervisor.change(.shortcuts(.pc), of: "mac")
        }
        #expect(control.appliedChanges.isEmpty)
    }
}
