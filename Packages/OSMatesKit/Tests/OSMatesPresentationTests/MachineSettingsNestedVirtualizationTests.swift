import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0205: the Hardware pane offers nested virtualization where this Mac's engine gives it, and osmatesd refuses it
// elsewhere with the reason.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineSettingsNestedVirtualizationTests {
    let store = FakeMachineStore()
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.settings.\(UUID().uuidString)")

    static func host(engineGivesIt: Bool) -> HostCapacity {
        HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)),
            engineNestedVirtualization: engineGivesIt)
    }

    func model(on host: HostCapacity, nested: Bool? = nil) async throws -> MachineSettingsModel {
        let library = MachineLibrary.fake(store: store, host: host)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        var machine = try await supervisor.createMachine(
            MachineRequest(name: "win", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.nestedVirtualization = nested
        try await store.update(machine)
        let service = ForwardingService(supervisor)
        let model = MachineSettingsModel(
            machine: machine.id, service: service,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            memory: memory, requestedPane: .hardware,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))
        #expect(await model.load())
        return model
    }

    @Test func turnsOnWhereTheEngineGivesIt() async throws {
        let model = try await model(on: Self.host(engineGivesIt: true))
        #expect(model.offersNestedVirtualization && !model.nestedVirtualization)

        await model.setNestedVirtualization(true)
        #expect(model.nestedVirtualization && model.error(of: .nestedVirtualization) == nil)
        #expect(!model.nestedVirtualizationIsUnavailable)
        await model.setNestedVirtualization(false)
        #expect(!model.nestedVirtualization)
    }

    @Test func isNotOfferedAndRefusedElsewhere() async throws {
        let model = try await model(on: Self.host(engineGivesIt: false))
        #expect(!model.offersNestedVirtualization)

        await model.setNestedVirtualization(true)
        #expect(
            model.error(of: .nestedVirtualization) as? ServiceError
                == .settingOutOfRange(NestedVirtualizationError.notOnThisMac.description))
        #expect(!model.nestedVirtualization)
    }

    // A machine that has it on a Mac without it shows the toggle, so that it can go off.
    @Test func staysOfferedWhileOnAMacWithoutIt() async throws {
        let model = try await model(on: Self.host(engineGivesIt: false), nested: true)
        #expect(model.offersNestedVirtualization && model.nestedVirtualizationIsUnavailable)

        await model.setNestedVirtualization(false)
        #expect(!model.nestedVirtualization && model.error(of: .nestedVirtualization) == nil)
    }
}
