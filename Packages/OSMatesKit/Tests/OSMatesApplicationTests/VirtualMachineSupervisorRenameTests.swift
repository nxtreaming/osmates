import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A name at any time, a running machine's worker told; a host name while it is shut down, ssh and the seed at once, a
// Linux guest at its next start (ADR-0235).
extension VirtualMachineSupervisorTests {
    private func kinds(_ supervisor: VirtualMachineSupervisor, of machine: MachineConfiguration) async throws
        -> [VirtualMachineEvent.Kind]
    {
        try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
    }

    @Test func renamesAStoppedMachineAndFindsItByEitherName() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)

        let info = try await supervisor.change(.rename(name: "  Build   Server ", hostName: nil), of: "dev")

        #expect(info.configuration?.name == "Build Server" && info.configuration?.hostName == "dev")
        #expect(try await library.machine(named: "build server").id == machine.id)
        #expect(try await library.machine(named: "DEV").id == machine.id)
        #expect(try await kinds(supervisor, of: machine).contains(.renamed(from: "dev", to: "Build Server")))
        #expect(control.appliedChanges.isEmpty, "no worker runs it")
    }

    @Test func aRunningMachinesWorkerTakesTheName() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        _ = try await supervisor.change(.rename(name: "Web", hostName: nil), of: "dev")

        #expect(control.appliedChanges == [.rename(name: "Web", hostName: nil)])
        let status = try await supervisor.virtualMachines().first { $0.id == machine.id }
        #expect(status?.name == "Web" && status?.hostName == "dev")
    }

    @Test func refusesANameAnotherMachineHasInEitherForm() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let web = try await libraryMachine(supervisor, name: "web")

        await #expect(throws: ServiceError.machineExists("DEV")) {
            _ = try await supervisor.change(.rename(name: "DEV", hostName: nil), of: "web")
        }
        await #expect(throws: ServiceError.machineExists("dev")) {
            _ = try await supervisor.change(.rename(name: nil, hostName: "dev"), of: "web")
        }
        await #expect(throws: ServiceError.invalidMachineName(MachineRequestProblem(.name, .name(.separator)))) {
            _ = try await supervisor.change(.rename(name: "a/b", hostName: nil), of: "web")
        }
        await #expect(throws: ServiceError.invalidMachineName(MachineRequestProblem(.hostName, .hostNameNotALabel))) {
            _ = try await supervisor.change(.rename(name: nil, hostName: "Web Two"), of: "web")
        }
        // Its own name in another case is its own.
        let info = try await supervisor.change(.rename(name: "Web", hostName: nil), of: web.id.description)
        #expect(info.configuration?.name == "Web")
    }

    @Test func aHostNameChangesWhileShutDownForSSHAndTheGuest() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        await #expect(throws: ServiceError.settingNeedsStoppedMachine("dev")) {
            _ = try await supervisor.change(.rename(name: nil, hostName: "build"), of: "dev")
        }
        launcher.exit(11)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        let info = try await supervisor.change(.rename(name: nil, hostName: "build"), of: "dev")

        #expect(info.configuration?.hostName == "build" && info.configuration?.name == "dev")
        let recorded = try await library.machine(named: "build")
        #expect(recorded.guestHostName == "build", "its agent sets it at the next start")
        #expect(await store.rewrittenSeeds[machine.id]?.last?.hostname == "build")
        #expect(await store.writtenSSHConfigurations.last?.contains("\nHost build build.osmates\n") == true)
        #expect(try await kinds(supervisor, of: machine).contains(.hostNameChanged(from: "dev", to: "build")))
    }

    @Test func aSpecFileMachineTakesItsNameFromTheFile() async throws {
        let supervisor = makeSupervisor()
        var spec = VirtualMachineSpec(
            name: "engine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "")))
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(
            throws: ServiceError.invalidSpecification("A machine from a spec file takes its name from the file.")
        ) {
            _ = try await supervisor.change(.rename(name: "Other", hostName: nil), of: "engine")
        }
    }

    @Test func aCloneTakesAHostNameFromItsName() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)

        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "Dev Box"))
        let again = try await supervisor.clone(CloneRequest(source: "dev", name: "Dev  Box 2"))

        #expect(clone.name == "Dev Box" && clone.hostName == "dev-box")
        #expect(again.name == "Dev Box 2" && again.hostName == "dev-box-2")
        await #expect(throws: ServiceError.machineExists("dev box")) {
            _ = try await supervisor.clone(CloneRequest(source: "dev", name: "dev box"))
        }
    }

    @Test func aCreationRecordsTheHostNameItMade() async throws {
        let supervisor = makeSupervisor()
        let machine = try await supervisor.createMachine(
            MachineRequest(
                name: "Máy ảo của Đạt", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        #expect(machine.name == "Máy ảo của Đạt" && machine.hostName == "may-ao-cua-dat")
        #expect(await store.seeds[machine.id]?.hostname == "may-ao-cua-dat")
    }
}
