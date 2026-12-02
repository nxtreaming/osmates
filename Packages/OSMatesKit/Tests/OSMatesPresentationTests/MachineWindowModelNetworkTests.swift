import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0078: the subtitle's network notice, and a start from the window whose network does not start.
extension MachineWindowModelTests {
    @Test func noticesAMachineWithoutANetwork() async throws {
        let (model, machine, run) = try await running()
        try await eventually(timeout: .seconds(3)) { model.networkNotice == .off }
        try await stop(model, machine, run)
        #expect(model.networkNotice == nil)
    }

    // A library machine on NAT, which osmatesd runs in worker 7.
    func runningOnNAT(hostNetwork: FakeHostNetwork = FakeHostNetwork()) async throws
        -> (model: MachineWindowModel, machine: FakeMachine, run: Task<Void, Never>)
    {
        var request = MachineRequest(
            name: "net", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        let configuration = try await supervisor.createMachine(request)
        _ = try await supervisor.startMachine(named: "net")
        return try await window(
            of: VirtualMachineSpec(
                id: configuration.id, name: "net", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/net/nvram.bin"))),
                network: .nat(macAddress: .randomLocallyAdministered()),
                display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux),
            hostNetwork: hostNetwork)
    }

    // A guest still without an address has no verdict; a lost attachment warns until the next check.
    @Test func noticesAGuestThatLostItsNetwork() async throws {
        engine.prepareGuest = { $0.addresses = [] }
        let (model, machine, run) = try await runningOnNAT()
        #expect(model.networkNotice == nil)
        machine.emit(.networkLost("bridge removed"))
        try await eventually(timeout: .seconds(3)) { model.networkNotice == .noInternet }
        try await stop(model, machine, run)
    }

    // Without name servers on the Mac the guest's way out is not checked, which does not warn either.
    @Test(arguments: [true, false]) func noticesNothingForAGuestThatDoesNotWarn(macHasNameServers: Bool) async throws {
        let servers = macHasNameServers ? [IPv4Address(0x0808_0808)] : []
        let (model, machine, run) = try await runningOnNAT(hostNetwork: FakeHostNetwork(servers))
        try await eventually(timeout: .seconds(3)) { model.report.network != nil }
        let expected: GuestNetwork =
            macHasNameServers ? .connected : .unchecked(reason: "the Mac has no name server")
        #expect(model.report.network == expected)
        #expect(model.networkNotice == nil)
        try await stop(model, machine, run)
    }

    @Test func aStartWhoseNetworkFailedSaysWhy() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.failed, detail: hung.description, startFailure: .network(hung), for: model.spec.id)

        do {
            _ = try await start.value
            Issue.record("the machine started")
        } catch {
            // The window offers Start Without Network, OK first (ADR-0104).
            let failure = model.recoverable(title: "net did not start", error)
            #expect(failure.explanation.code == "networkUnavailable")
            #expect(failure.actions == [.start(machine: model.spec.name, withoutNetwork: true, queue: false)])
        }
    }

    @Test func startsOnceWithoutTheNetwork() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true, withoutNetwork: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: model.spec.id)

        #expect(assignment.spec.network == nil)
        #expect(try await start.value == 42)
    }
}
