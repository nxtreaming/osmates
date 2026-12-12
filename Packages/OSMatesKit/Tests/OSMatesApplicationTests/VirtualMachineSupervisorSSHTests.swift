import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What osmatesd sets up before the person's ssh connects: the key, the pin and the names (ADR-0056).
extension VirtualMachineSupervisorTests {
    static let hostKeyFile = "/etc/ssh/ssh_host_ed25519_key.pub"

    var authorizations: [GuestCommand] {
        control.guest.commands.filter { $0.arguments.first == "/bin/sh" }
    }

    var cloudInitWaits: Int {
        control.guest.commands.count { $0.arguments == ["/usr/bin/cloud-init", "status", "--wait"] }
    }

    // A running Linux machine of the library whose guest has a host key.
    func sshMachine(_ supervisor: VirtualMachineSupervisor, hostKey seed: UInt8 = 1) async throws
        -> MachineConfiguration
    {
        let machine = try await createMachine(in: supervisor)
        try await run(machine, in: supervisor)
        control.guest[file: Self.hostKeyFile] = Data((FakeSSHKeys.line(seed) + "\n").utf8)
        return machine
    }

    @Test func givesTheEndpointOfARunningLibraryMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)

        let endpoint = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)

        #expect(endpoint.name == "dev" && endpoint.hostName == "dev")
        #expect(endpoint.system == .linux && endpoint.home == "/home/me")
        #expect(endpoint.addresses == [IPv4Address("192.168.64.2")].compactMap(\.self))
        #expect(endpoint.configuration == store.sshConfiguration)
        let pin = try #require(await store.pins[machine.id])
        let hostKey = try FakeSSHKeys.ed25519(1)
        #expect(pin.alias == machine.id.description.lowercased() && pin.keys == [hostKey])
        let authorize = try #require(authorizations.last)
        let key = try #require(await store.sshKeys[machine.id])
        #expect(authorize.user == "me")
        #expect(authorize.standardInput == Data("\(key.line) osmates dev\n".utf8))
        #expect(cloudInitWaits == 1, "cloud-init has replaced a clone's host keys before they are pinned")
        #expect(await store.writtenSSHConfigurations.last?.contains("Host dev dev.osmates\n") == true)
    }

    @Test func pinsTheHostKeyAtTheFirstRequestAndKeepsIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        _ = try await supervisor.sshEndpoint(of: machine.id.description, user: nil, renewHostKey: false)

        let hostKey = try FakeSSHKeys.ed25519(1)
        #expect(await store.pins[machine.id]?.keys == [hostKey])
        #expect(await store.keysMade == 1, "the key is made once")
        #expect(cloudInitWaits == 1, "a pinned machine's keys are compared at once")
    }

    @Test func refusesAChangedHostKeyUntilThePinIsRenewed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        control.guest[file: Self.hostKeyFile] = Data(FakeSSHKeys.line(2).utf8)

        await #expect(throws: ServiceError.sshHostKeyChanged("dev")) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
        let (pinned, renewed) = (try FakeSSHKeys.ed25519(1), try FakeSSHKeys.ed25519(2))
        #expect(await store.pins[machine.id]?.keys == [pinned], "the pin is as it was")

        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: true)
        #expect(await store.pins[machine.id]?.keys == [renewed])
    }

    @Test func refusesAPinThatCannotBeReadUntilItIsRenewed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        await store.setPinReadFailure(TestFailure())
        control.guest[file: Self.hostKeyFile] = Data(FakeSSHKeys.line(2).utf8)

        await #expect {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        } throws: { error in
            guard case ServiceError.sshHostKeysUnreadable(machine: "dev", _) = error else { return false }
            return (error as? ServiceError)?.explanation.actions == [.renewHostKey(machine: "dev")]
        }
        #expect(await store.pins[machine.id]?.keys == [try FakeSSHKeys.ed25519(1)], "the pin is as it was")

        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: true)
        #expect(await store.pins[machine.id]?.keys == [try FakeSSHKeys.ed25519(2)])
    }

    @Test func listsTheNamesTheConfigurationServes() async throws {
        let person = FakePersonSSHConfiguration()
        let store = FakeMachineStore()
        let library = MachineLibrary.fake(store: store, personSSH: person)
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100,
            version: "1.0")
        let machine = try await createMachine(in: supervisor)

        #expect(try await supervisor.library().machines.first?.ssh == SSHNames(hostName: "dev"))

        person.patterns = ["dev"]
        let listed = try await supervisor.library().machines.first { $0.id == machine.id }
        #expect(listed?.ssh == SSHNames(hostName: "dev", withheld: .pattern("dev")))
        #expect(await store.writtenSSHConfigurations.last?.contains("\nHost dev.osmates\n") == true)
    }

    @Test func authorizesTheKeyForTheAccountSSHNames() async throws {
        let supervisor = makeSupervisor()
        _ = try await sshMachine(supervisor)

        let endpoint = try await supervisor.sshEndpoint(of: "dev", user: "other", renewHostKey: false)

        #expect(endpoint.home == "/home/other")
        #expect(authorizations.last?.user == "other")
        await #expect(throws: ServiceError.invalidInput("\"a b\" is not an account name.")) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: "a b", renewHostKey: false)
        }
    }

    @Test func servesATakenNameQualified() async throws {
        let store = FakeMachineStore()
        let library = MachineLibrary.fake(store: store, personSSH: FakePersonSSHConfiguration(["dev*"]))
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100,
            version: "1.0", timing: VirtualMachineSupervisor.Timing(sshAddressWait: .milliseconds(300)))
        let machine = try await createMachine(in: supervisor)
        try await run(machine, in: supervisor)
        control.guest[file: Self.hostKeyFile] = Data(FakeSSHKeys.line(1).utf8)

        #expect(try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false).hostName == "dev.osmates")
    }

    @Test func refusesAStoppedMachineWithTheCommandThatStartsIt() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.sshUnavailable("dev is not running; ssh reaches it once it is started.")) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
        #expect(control.guest.commands.isEmpty)
    }

    @Test func refusesAPausedMachineWithItsReason() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)

        await #expect(throws: ServiceError.machinePaused(machine.name, Self.fullVolume)) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
    }

    // ADR-0104 point 11: osmatesd's own refusal keeps the hold's reason, which says the machine goes on by itself.
    @Test func aRefusalWhilePausedForRoomSaysTheMachineContinuesByItself() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        let hold = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30)
        try await supervisor.report(.paused, detail: hold.description, pauseReason: hold, for: machine.id)

        do {
            _ = try await supervisor.guest(.clipboardState, in: machine.id)
            Issue.record("the clipboard was read")
        } catch let error as ServiceError {
            #expect(error == .machinePaused(machine.name, hold.description, reason: hold))
            #expect(error.explanation.kind == .temporary)
            #expect(error.explanation.suggestion?.contains("continues by itself once the volume has room") == true)
        }
    }

    // The worker refuses the wait for the agent once the host holds the machine (ADR-0073 point 2).
    @Test func endsAtOnceWhenTheHostHoldsTheMachineDuringTheWait() async throws {
        let supervisor = makeSupervisor(sshAddressWait: .seconds(30))
        let machine = try await sshMachine(supervisor)
        let hold = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30)
        let paused = ServiceError.machinePaused(machine.name, hold.description)
        control.agentWaitRefusal = paused

        let asked = ContinuousClock.now
        await #expect(throws: paused) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
        #expect(ContinuousClock.now - asked < .seconds(5), "at the hold, not at the wait's end")
        #expect(authorizations.isEmpty)
    }

    // A deleted machine waits in the trash, where nothing answers ssh; its key, pin and Host go with the delete.
    @Test func refusesAMachineWhoseDeleteWaitsAndForgetsItOnceDeleted() async throws {
        let supervisor = makeSupervisor()
        let machine = try await sshMachine(supervisor)
        _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await Task.sleep(for: .milliseconds(300))

        await #expect(throws: ServiceError.machineBeingDeleted("dev")) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }

        launcher.exit(7)
        try await deletion.value
        #expect(await store.sshKeys[machine.id] == nil)
        #expect(await store.pins[machine.id] == nil)
        #expect(await store.writtenSSHConfigurations.last?.contains("Host dev") == false)
        await #expect(throws: ServiceError.noSuchMachine("dev")) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
    }

    @Test func refusesAMachineFromASpecFile() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect {
            _ = try await supervisor.sshEndpoint(of: spec.name, user: nil, renewHostKey: false)
        } throws: { error in
            guard case ServiceError.sshUnavailable(let reason) = error else { return false }
            return reason.contains("spec file")
        }
        await #expect(throws: ServiceError.noSuchMachine("nothing")) {
            _ = try await supervisor.sshEndpoint(of: "nothing", user: nil, renewHostKey: false)
        }
    }

    // ssh goes through the guest agent instead (ADR-0084).
    @Test func answersAGuestWithoutAnIPv4AddressWithNone() async throws {
        let supervisor = makeSupervisor()
        _ = try await sshMachine(supervisor)
        control.guest.addresses = [GuestAddress(interface: "enp0s1", address: "fe80::1")]

        let endpoint = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)

        #expect(endpoint.addresses.isEmpty)
        #expect(!control.guest.commands.isEmpty, "the key was authorized through the agent")
    }

    // A machine started without its network device has no address to wait for: ssh goes through the guest agent
    // at once (ADR-0084).
    @Test func answersAtOnceForAMachineWithoutANetworkDevice() async throws {
        let supervisor = makeSupervisor(sshAddressWait: .seconds(20))
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: machine.name, options: StartOptions(withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        control.guest[file: Self.hostKeyFile] = Data((FakeSSHKeys.line(1) + "\n").utf8)
        control.guest.addresses = []
        control.readiness = GuestReadiness(network: .off, clock: .synced(offset: .milliseconds(0)))
        let started = ContinuousClock.now

        let endpoint = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)

        #expect(endpoint.addresses.isEmpty)
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    // A guest's agent can start before DHCP answers, so the worker's verdict can come before the address (ADR-0078).
    @Test func waitsForAnAddressAfterTheVerdict() async throws {
        let supervisor = makeSupervisor(sshAddressWait: .seconds(10))
        _ = try await sshMachine(supervisor)
        control.readiness = GuestReadiness(network: .noAddress, clock: .synced(offset: .milliseconds(0)))
        let guest = control.guest
        guest.addresses = []
        let address = Task {
            try await Task.sleep(for: .milliseconds(100))
            guest.addresses = [GuestAddress(interface: "enp0s1", address: "192.168.64.2")]
        }

        let endpoint = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)

        try await address.value
        #expect(endpoint.addresses == [IPv4Address("192.168.64.2")].compactMap(\.self))
    }

    @Test func refusesWhenTheGuestAgentDoesNotAnswer() async throws {
        let supervisor = makeSupervisor()
        _ = try await sshMachine(supervisor)
        control.guest.disconnect()

        await #expect {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        } throws: { error in
            guard case ServiceError.sshUnavailable(let reason) = error else { return false }
            return reason.contains("guest agent")
        }
    }
}
