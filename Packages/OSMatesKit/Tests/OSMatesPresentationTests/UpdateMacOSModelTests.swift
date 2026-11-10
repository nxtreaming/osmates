import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Update macOS… over the real supervisor, watch and job queue, with a fake macOS guest whose Software Update offers
// macOS 27.2 (ADR-0133).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UpdateMacOSModelTests {
    nonisolated static let program = SoftwareUpdateCommand.program
    nonisolated static let listing =
        "* Label: macOS 27.2-26B123\n\tTitle: macOS 27.2, Version: 27.2, Size: 6067473KiB, Recommended: YES, "
        + "Action: restart, \n"
    static let password = "s3cret-pass"

    let store = FakeMachineStore()
    let secrets = FakeSecretStore()
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let service: ForwardingService
    let agent: FakeGuestAgent
    let control: FakeMachineControl
    let jobs: JobQueue
    let updates: MacOSUpdates

    init() {
        library = .fake(store: store, secrets: secrets)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        service = ForwardingService(supervisor)
        agent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { command in
            guard command.arguments.first == Self.program else { return GuestCommandResult(exitCode: 0) }
            if command.arguments.dropFirst().first == "--install" { return GuestCommandResult(exitCode: 0) }
            return GuestCommandResult(exitCode: 0, standardOutput: Data(Self.listing.utf8))
        }
        agent.operatingSystem = "macOS 27.0.1"
        control = FakeMachineControl(guest: agent)
        updates = MacOSUpdates(
            supervisor: supervisor, library: library,
            timing: MacOSUpdates.Timing(
                installWait: GuestWait(stall: .seconds(5), cap: .seconds(5), kind: .following),
                restartWait: .milliseconds(200), poll: .milliseconds(10)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), macOSUpdates: updates)
    }

    func mac(running: Bool = true) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(image: RestoreImage.catalogID, build: "26A434", version: "27.0.1"),
            account: GuestAccount(user: "ana"))
        try await store.update(machine)
        guard running else { return machine }
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await supervisor.record(.agentConnected(agent: "0.2.0"), for: machine.id)
        return machine
    }

    func model() -> UpdateMacOSModel {
        UpdateMacOSModel(machine: "mac", service: service, jobs: jobs, poll: .milliseconds(20))
    }

    func installs() -> [GuestCommand] {
        agent.commands.filter { $0.arguments.dropFirst().first == "--install" }
    }

    @Test func listsWhatSoftwareUpdateOffersAndChangesNothing() async throws {
        let machine = try await mac()
        let model = model()
        #expect(model.offersUpdate, "Cancel and Update while it lists")

        await model.list()

        guard case .listed(let result) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(result.version == MacOSVersion("27.0.1"))
        #expect(result.update?.label == "macOS 27.2-26B123" && result.update?.size == 6_067_473 * 1024)
        #expect(model.canInstall)
        #expect(model.offersUpdate)
        #expect(installs().isEmpty)
        #expect(try await library.snapshots(of: machine).isEmpty)
    }

    // The password goes to osmatesd before the install, and never stays in the model.
    @Test func asksForThePasswordOSMatesLacksThenSavesAndInstalls() async throws {
        let machine = try await mac()
        let model = model()
        await model.list()

        await model.install()

        guard case .needsPassword = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(!model.canInstall, "no password typed yet")
        #expect(model.offersUpdate)
        #expect(installs().isEmpty)
        #expect(try await library.snapshots(of: machine).isEmpty, "nothing saved without the password")

        model.password = Self.password
        let installing = Task { await model.install() }
        while case .needsPassword = model.phase {
            await Task.yield()
        }
        guard case .installing = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(!model.offersUpdate, "Close alone once the install began")
        await installing.value

        guard case .finished(let result) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(model.password.isEmpty)
        #expect(!model.offersUpdate, "Close alone once it installed")
        #expect(try await library.password(of: machine) == Self.password)
        #expect(result.snapshot?.name == "Before macOS 27.2")
        #expect(result.outcome == .notRestarted)
        #expect(installs().first?.standardInput == Data("\(Self.password)\n".utf8))
        #expect(try await library.snapshots(of: machine).count == 1)
    }

    @Test func saysWhyAStoppedMachineIsNotUpdated() async throws {
        _ = try await mac(running: false)
        let model = model()

        await model.list()

        guard case .failed(let explanation) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(explanation.code == ServiceError.EncodedCase.machineNotRunning.rawValue)
        #expect(!model.canInstall)
        #expect(!model.offersUpdate)
    }
}
