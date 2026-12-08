import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0243: each part through its own change, the network blocked or the allowlist kept.
extension VirtualMachineSupervisorTests {
    func reachingWindows(egress: EgressPolicy = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("pypi.org")]))
        async throws -> MachineConfiguration
    {
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"), clipboard: .both,
            shares: [
                SharedFolder(name: "src", folder: URL(filePath: "/Users/me/src")),
                SharedFolder(name: "docs", folder: URL(filePath: "/Users/me/docs"), readOnly: true),
            ],
            forwards: [PortForward(hostPort: 8080, guestPort: 80)], egress: egress,
            usbDevices: [USBDeviceKey(vendorID: 0x046d, productID: 0xc52b, name: "Receiver")])
        try await store.update(machine)
        return machine
    }

    @Test func theReachSaysEveryPart() async throws {
        let supervisor = makeSupervisor()
        _ = try await reachingWindows()

        let reach = try #require(try await supervisor.info(of: "win").reach)

        #expect(reach.shares == [.init(name: "src", readOnly: false), .init(name: "docs", readOnly: true)])
        #expect(reach.clipboard == .both && reach.dragAndDrop == true)
        #expect(reach.network == .init(mode: .allowlist, rules: 1))
        #expect(reach.usbDevices.map(\.hexID) == ["046d:c52b"])
        #expect(reach.forwards.map(\.hostPort) == [8080])
        #expect(!reach.isIsolated && !reach.reachesNothing)
    }

    @Test func isolatingAStoppedMachineCutsEveryPartAndBlocksItsNetwork() async throws {
        let supervisor = makeSupervisor()
        _ = try await reachingWindows()

        let report = try await supervisor.isolate("win", network: .blocked)

        #expect(Set(report.cut) == Set(IsolationPart.allCases))
        #expect(report.failed.isEmpty && report.restartNeeded.isEmpty)
        #expect(report.reach.reachesNothing)
        let machine = try await library.machine(named: "win")
        #expect(machine.shares.isEmpty && machine.clipboard == .off && machine.dragAndDrop == false)
        #expect(machine.forwards == nil && machine.usbDevices?.isEmpty != false)
        #expect(machine.egressPolicy == EgressPolicy(mode: .blocked, rules: [try EgressRule("pypi.org")]))

        let again = try await supervisor.isolate("win", network: .blocked)
        #expect(again.cut.isEmpty && again.failed.isEmpty, "nothing was left to turn off")
    }

    @Test func keepingTheAllowlistLeavesTheNetworkAsItIs() async throws {
        let supervisor = makeSupervisor()
        _ = try await reachingWindows()

        let report = try await supervisor.isolate("win", network: .keepAllowlist)

        #expect(!report.cut.contains(.network))
        #expect(report.reach.isIsolated && !report.reach.reachesNothing)
        #expect(report.reach.network == .init(mode: .allowlist, rules: 1))
        #expect(try await library.machine(named: "win").egressPolicy.mode == .allowlist)
    }

    @Test func anOpenMachineHasNoAllowlistToKeep() async throws {
        let supervisor = makeSupervisor()
        _ = try await reachingWindows(egress: .open)

        await #expect(throws: ServiceError.self) { _ = try await supervisor.isolate("win", network: .keepAllowlist) }
        #expect(try await library.machine(named: "win").clipboard == .both, "nothing changed")
    }

    // A running machine's worker takes each change first, as the person's own changes go.
    @Test func isolatingARunningMachineGoesThroughItsWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.change(.clipboard(.both), of: machine.name)
        try await run(machine, in: supervisor)

        let report = try await supervisor.isolate(machine.name, network: .blocked)

        #expect(report.failed.isEmpty)
        #expect(Set(report.cut) == [.network, .clipboard])
        #expect(control.appliedChanges.contains(.clipboard(.off)))
        #expect(try await library.machine(named: machine.name).egressPolicy.mode == .blocked)
        #expect(report.reach.dragAndDrop == nil, "a Linux guest takes no drag")
    }
}
