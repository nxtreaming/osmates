import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The watch saves a running macOS machine while Software Update offers it an update that restarts it, and Update
// macOS… saves it before it installs, never installing without the save (ADR-0133). Dates are the test's; the guest
// is a fake agent answering softwareupdate.
@Suite(.timeLimit(.minutes(1))) struct MacOSUpdatesTests {
    static let program = SoftwareUpdateCommand.program
    static let offered = [
        "Software Update Tool", "", "Finding available software",
        "Software Update found the following new or updated software:",
        "* Label: Command Line Tools for Xcode 27.2-27.2",
        "\tTitle: Command Line Tools for Xcode 27.2, Version: 27.2, Size: 521120KiB, Recommended: YES, ",
        "* Label: macOS 27.2-26B123",
        "\tTitle: macOS 27.2, Version: 27.2, Size: 6067473KiB, Recommended: YES, Action: restart, ", "",
    ].joined(separator: "\n")
    static let toolsOnly = [
        "* Label: Command Line Tools for Xcode 27.2-27.2",
        "\tTitle: Command Line Tools for Xcode 27.2, Version: 27.2, Size: 521120KiB, Recommended: YES, ", "",
    ].joined(separator: "\n")
    static let password = "s3cret-pass"

    struct Script: Sendable {
        var listing = GuestCommandResult(exitCode: 0, standardOutput: Data(MacOSUpdatesTests.offered.utf8))
        var install = GuestCommandResult(exitCode: 0)
        // How many snapshots the worker had taken when softwareupdate began to install.
        var snapshotsAtInstall: [Int] = []
    }

    let store = FakeMachineStore()
    let secrets = FakeSecretStore()
    let audit = FakeAuditRecorder()
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let script = Locked(Script())
    let agent: FakeGuestAgent
    let control: FakeMachineControl
    let date = Locked(Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down)))

    init() {
        library = .fake(store: store, secrets: secrets)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)), audit: audit)
        let script = script
        let worker = Locked<FakeMachineControl?>(nil)
        agent = FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS)) { command in
            guard command.arguments.first == Self.program else { return GuestCommandResult(exitCode: 0) }
            if command.arguments.dropFirst().first == "--install" {
                let taken = worker.value?.snapshots.count ?? -1
                return script.withLock { script in
                    script.snapshotsAtInstall.append(taken)
                    return script.install
                }
            }
            return script.value.listing
        }
        agent.operatingSystem = "macOS 27.0.1"
        control = FakeMachineControl(guest: agent)
        worker.withLock { $0 = control }
    }

    func makeUpdates(restartWait: Duration = .seconds(5)) async -> MacOSUpdates {
        let date = date
        let updates = MacOSUpdates(
            supervisor: supervisor, library: library,
            timing: MacOSUpdates.Timing(
                installWait: GuestWait(stall: .seconds(5), cap: .seconds(5), kind: .following),
                restartWait: restartWait, poll: .milliseconds(10)),
            now: { date.value })
        await supervisor.notify(with: updates)
        return updates
    }

    @discardableResult
    func macOS(_ name: String = "mac", ephemeral: Bool = false) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(image: RestoreImage.catalogID, build: "26A434", version: "27.0.1"),
            account: GuestAccount(user: "ana"), isEphemeral: ephemeral)
        try await store.update(machine)
        return machine
    }

    func run(_ machine: MachineConfiguration, control: FakeMachineControl? = nil, worker: Int32 = 7) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control ?? self.control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await supervisor.record(.agentConnected(agent: "0.2.0"), for: machine.id)
    }

    func advance(_ seconds: TimeInterval, _ updates: MacOSUpdates) async {
        date.withLock { $0 += seconds }
        await updates.check(now: date.value)
    }

    func saves(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await library.snapshots(of: machine).filter { $0.origin.kind == .beforeMacOSUpdate }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func listings() -> Int {
        agent.commands.filter { $0.arguments == [Self.program, "--list"] }.count
    }

    func installs() -> [GuestCommand] {
        agent.commands.filter { $0.arguments.dropFirst().first == "--install" }
    }

    func events(of machine: MachineConfiguration) async throws -> [VirtualMachineEvent.Kind] {
        try await supervisor.events(after: nil, of: machine.name, waiting: .zero).map(\.kind)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await condition())
    }

    // MARK: - The watch

    @Test func listsTwoMinutesIntoAStartAndSavesWhileAnUpdateIsOffered() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await run(mac)

        await advance(60, updates)
        #expect(listings() == 0, "a minute into the start")
        #expect(try await library.machine(named: "mac").macOS?.version == MacOSVersion("27.0.1"))
        await advance(60, updates)
        #expect(listings() == 1)

        let record = try #require(try await library.machine(named: "mac").macOS)
        #expect(record.offer?.update == MacOSVersion("27.2") && record.offer?.since == date.value)
        let save = try #require(try await saves(of: mac).first)
        #expect(save.name == "Before macOS 27.2")
        #expect(
            save.origin
                == .beforeMacOSUpdate(
                    MacOSUpdateMark(
                        from: try #require(MacOSVersion("27.0.1")), to: MacOSVersion("27.2"), requested: false)))
        #expect(!save.includesMemory, "the policy saves no memory")
        // The trail records it as osmatesd's own snapshot, by its origin.
        #expect(
            audit.notes.contains { note in
                if case .snapshot(let machine, let snapshot) = note {
                    machine.id == mac.id && snapshot.id == save.id
                } else {
                    false
                }
            })
        let info = try await supervisor.info(of: "mac")
        #expect(info.snapshots.contains { $0.id == save.id })
    }

    @Test func savesEverySixHoursOnTheFirstDayThenDaily() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await run(mac)
        await advance(120, updates)
        #expect(try await saves(of: mac).count == 1)

        await advance(6 * 3600 - 60, updates)
        #expect(try await saves(of: mac).count == 1, "not within 6 hours")
        await advance(60, updates)
        #expect(try await saves(of: mac).count == 2)
        #expect(listings() == 2, "listed again 6 hours on")

        await advance(6 * 3600, updates)
        await advance(6 * 3600, updates)
        #expect(try await saves(of: mac).count == 4, "at 12 and 18 hours")
        // The offer is a day old now; the next save comes a day after the last, at 18 hours.
        await advance(6 * 3600, updates)
        await advance(6 * 3600, updates)
        #expect(try await saves(of: mac).count == 4, "not at 24 or 30 hours")
        await advance(12 * 3600 - 60, updates)
        #expect(try await saves(of: mac).count == 4, "a minute short of a day after the last")
        await advance(60, updates)
        #expect(try await saves(of: mac).count == 5, "a day after the last")
    }

    @Test func savesNothingWhenNothingRestartsTheMachine() async throws {
        script.withLock {
            $0.listing = GuestCommandResult(exitCode: 0, standardOutput: Data(Self.toolsOnly.utf8))
        }
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await run(mac)

        await advance(120, updates)
        #expect(listings() == 1)
        #expect(try await saves(of: mac).isEmpty)
        #expect(try await library.machine(named: "mac").macOS?.offer == nil)
    }

    @Test func leavesLinuxAndTemporaryMachinesAlone() async throws {
        let updates = await makeUpdates()
        let debian = try await supervisor.createMachine(
            MachineRequest(name: "debian", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        try await run(debian)
        let temporary = try await macOS("temp", ephemeral: true)
        try await run(temporary, control: FakeMachineControl(guest: agent), worker: 8)

        await advance(3 * 60, updates)
        #expect(listings() == 0)
        #expect(try await library.machine(named: "debian").macOS == nil)
    }

    @Test func aSaveThatFailsIsAnEventAndWaitsHalfAnHour() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        control.snapshotRefusal = .snapshotFailed("the volume is full")
        try await run(mac)

        func failures() async throws -> [String] {
            try await events(of: mac).compactMap {
                if case .macOSUpdateNotSaved(MacOSVersion("27.2"), let reason) = $0 { reason } else { nil }
            }
        }
        await advance(120, updates)
        #expect(try await failures().count == 1)
        #expect(try await failures().first?.contains("the volume is full") == true)
        await advance(29 * 60, updates)
        #expect(try await failures().count == 1, "it waits")
        control.snapshotRefusal = nil
        await advance(60, updates)
        #expect(try await failures().count == 1)
        #expect(try await saves(of: mac).count == 1)
    }

    // An update installed from the guest's own System Settings: the agent comes back with another version.
    @Test func aChangedVersionNamesTheSnapshotThatGoesBack() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await run(mac)
        await advance(120, updates)
        let save = try #require(try await saves(of: mac).first)

        agent.operatingSystem = "macOS 27.2"
        try await supervisor.record(.agentLost, for: mac.id)
        await advance(60, updates)
        try await supervisor.record(.agentConnected(agent: "0.2.0"), for: mac.id)
        await advance(60, updates)

        let changed = try await events(of: mac).compactMap { kind -> VirtualMachineEvent.Kind? in
            if case .macOSChanged = kind { kind } else { nil }
        }
        #expect(
            changed == [
                .macOSChanged(
                    from: try #require(MacOSVersion("27.0.1")), to: try #require(MacOSVersion("27.2")),
                    wayBack: SnapshotReference(save))
            ])
        let record = try #require(try await library.machine(named: "mac").macOS)
        #expect(record.version == MacOSVersion("27.2") && record.offer == nil)
        #expect(record.wayBack == SnapshotReference(save))
    }

    // Software Update in the new version offers the next one: its saves never push out the way back.
    @Test func pruneLeavesTheWayBack() async throws {
        let updates = await makeUpdates()
        var mac = try await macOS()
        mac.snapshotPolicy.keep = 1
        try await store.update(mac)
        try await run(mac)
        await advance(120, updates)
        let back = try #require(try await saves(of: mac).first)

        agent.operatingSystem = "macOS 27.2"
        script.withLock {
            $0.listing = GuestCommandResult(
                exitCode: 0,
                standardOutput: Data(
                    ("* Label: macOS 27.2.1-26B131\n\tTitle: macOS 27.2.1, Version: 27.2.1, Size: 6065189KiB, "
                        + "Recommended: YES, Action: restart, \n").utf8))
        }
        try await supervisor.record(.agentLost, for: mac.id)
        await advance(60, updates)
        try await supervisor.record(.agentConnected(agent: "0.2.0"), for: mac.id)
        await advance(60, updates)
        await advance(6 * 3600, updates)
        await advance(6 * 3600, updates)
        await advance(6 * 3600, updates)

        let saves = try await saves(of: mac)
        #expect(saves.map(\.id).contains(back.id), "the way back to 27.0.1 stays")
        #expect(saves.count == 2, "Keep 1 holds the newest save from 27.2 beside it")
        #expect(saves.last?.origin.macOSUpdate?.from == MacOSVersion("27.2"))
        #expect(try await library.machine(named: "mac").macOS?.wayBack == SnapshotReference(back))
    }

    // The guest is the snapshot's again, which its agent reports at its next connection, with no change event.
    @Test func aRevertForgetsTheRecordAndASnapshotsCloneHasNone() async throws {
        let mac = try await macOS()
        let snapshot = try await supervisor.takeSnapshot(of: mac, origin: .manual, includingMemory: false)
        var recorded = try await library.machine(named: "mac")
        recorded.macOS = MacOSRecord(version: try #require(MacOSVersion("27.2")), reportedAt: date.value)
        try await store.update(recorded)

        let clone = try await supervisor.cloneMachine(CloneRequest(source: "mac", name: "copy"))
        #expect(clone.macOS == recorded.macOS, "a machine's clone runs what it ran")
        let snapshotClone = try await supervisor.cloneMachine(
            CloneRequest(source: "mac", snapshot: snapshot.id.uuidString, name: "older"))
        #expect(snapshotClone.macOS == nil)
        let reverted = try await library.revert(recorded, to: snapshot)
        #expect(reverted.macOS == nil)
    }

    // MARK: - Update macOS…

    @Test func savesTheMachineBeforeItInstallsAndFollowsTheRestart() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)
        script.withLock {
            $0.install = GuestCommandResult(
                exitCode: 0,
                standardOutput: Data("Downloading macOS 27.2\nPassword: \(Self.password)\nRestarting...\n".utf8))
        }
        let output = Locked(Data())

        let job = Task {
            try await updates.update(
                machine: "mac", label: nil, install: true,
                output: { stream, data in
                    if stream == .standardOutput { output.withLock { $0.append(data) } }
                })
        }
        try await eventually { installs().count == 1 }
        agent.operatingSystem = "macOS 27.2"
        try await supervisor.record(.agentLost, for: mac.id)
        try await supervisor.record(.agentConnected(agent: "0.2.0"), for: mac.id)
        let result = try await job.value

        let install = try #require(installs().first)
        #expect(
            install.arguments == [
                Self.program, "--install", "macOS 27.2-26B123", "--restart", "--user", "ana", "--stdinpass",
            ])
        #expect(install.user == "ana", "the account whose password the Keychain keeps")
        #expect(install.standardInput == Data("\(Self.password)\n".utf8))
        #expect(script.value.snapshotsAtInstall == [1], "the snapshot came first")
        let snapshot = try #require(result.snapshot)
        #expect(snapshot.name == "Before macOS 27.2")
        #expect(snapshot.origin.macOSUpdate?.requested == true)
        #expect(result.outcome == .updated(to: try #require(MacOSVersion("27.2"))))
        #expect(result.account == "ana")
        let shown = String(decoding: output.value, as: UTF8.self)
        #expect(shown.contains("Downloading macOS 27.2"))
        #expect(!shown.contains(Self.password) && shown.contains("(a line with the password, left out)"))
        #expect(!String(describing: result).contains(Self.password))
    }

    @Test func aSaveThatFailsInstallsNothing() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)
        control.snapshotRefusal = .snapshotFailed("the volume is full")

        await #expect {
            try await updates.update(machine: "mac", label: nil, install: true)
        } throws: { error in
            guard case .macOSUpdate("mac", .notSaved(let reason)) = error as? ServiceError else { return false }
            return reason.contains("the volume is full")
        }
        #expect(installs().isEmpty)
        #expect(listings() == 1)
        #expect(try await saves(of: mac).isEmpty)
    }

    @Test func refusesWhatItCannotUpdateBeforeItSavesAnything() async throws {
        let updates = await makeUpdates()
        let debian = try await supervisor.createMachine(
            MachineRequest(name: "debian", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        await #expect(throws: ServiceError.macOSUpdate(machine: "debian", .notMacOS)) {
            try await updates.update(machine: "debian", label: nil, install: true)
        }
        let stopped = try await macOS("stopped")
        await #expect(throws: ServiceError.machineNotRunning("stopped")) {
            try await updates.update(machine: "stopped", label: nil, install: true)
        }
        let temporary = try await macOS("temp", ephemeral: true)
        await #expect(throws: ServiceError.macOSUpdate(machine: "temp", .temporary)) {
            try await updates.update(machine: "temp", label: nil, install: true)
        }

        let mac = try await macOS()
        try await run(mac)
        await #expect(throws: ServiceError.noPassword(machine: "mac")) {
            try await updates.update(machine: "mac", label: nil, install: true)
        }
        try await library.setPassword(Self.password, of: mac)
        await #expect(throws: ServiceError.macOSUpdate(machine: "mac", .noSuchUpdate(label: "macOS 27.9"))) {
            try await updates.update(machine: "mac", label: "macOS 27.9", install: true)
        }
        await #expect(
            throws: ServiceError.macOSUpdate(machine: "mac", .notASystemUpdate("Command Line Tools for Xcode 27.2"))
        ) {
            try await updates.update(machine: "mac", label: "Command Line Tools for Xcode 27.2-27.2", install: true)
        }
        script.withLock {
            $0.listing = GuestCommandResult(
                exitCode: 0,
                standardOutput: Data(
                    "* Label: macOS 28.0-27A100\n\tTitle: macOS 28, Version: 28.0, Recommended: YES, Action: restart,\n"
                        .utf8))
        }
        await #expect(throws: ServiceError.macOSUpdate(machine: "mac", .upgrade(title: "macOS 28", major: 28))) {
            try await updates.update(machine: "mac", label: "macOS 28.0-27A100", install: true)
        }
        let upToDate = try await updates.update(machine: "mac", label: nil, install: true)
        #expect(upToDate.update == nil && upToDate.upgrade?.label == "macOS 28.0-27A100")
        #expect(upToDate.text.description.hasPrefix("macOS 27.0.1 in mac is up to date. macOS 28.0 is offered"))

        #expect(installs().isEmpty)
        for machine in [debian, stopped, temporary, mac] {
            #expect(try await library.snapshots(of: machine).isEmpty, "\(machine.name)")
        }
    }

    @Test func listingChangesNothing() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await run(mac)

        let result = try await updates.update(machine: "mac", label: nil, install: false)

        #expect(result.items.map(\.label) == ["Command Line Tools for Xcode 27.2-27.2", "macOS 27.2-26B123"])
        #expect(result.update?.label == "macOS 27.2-26B123" && result.snapshot == nil && result.outcome == nil)
        #expect(installs().isEmpty)
        #expect(try await saves(of: mac).isEmpty)
        #expect(try await library.machine(named: "mac").macOS?.offer?.update == MacOSVersion("27.2"))
    }

    @Test func aFailedInstallNamesTheSnapshotThatStays() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)
        script.withLock {
            $0.install = GuestCommandResult(
                exitCode: 1, standardOutput: Data("Downloading\nError: \(Self.password) refused\n".utf8),
                standardError: Data("Failed to authenticate\n".utf8))
        }

        await #expect {
            try await updates.update(machine: "mac", label: "macOS 27.2-26B123", install: true)
        } throws: { error in
            guard
                case .macOSUpdate(_, .installFailed(let code, let lines, let account, let name, let id)) =
                    error as? ServiceError
            else { return false }
            return code == 1 && account == "ana" && name == "Before macOS 27.2"
                && lines.contains("Failed to authenticate") && !lines.joined().contains(Self.password)
                && lines.contains("(a line with the password, left out)") && id != UUID()
        }
        #expect(try await saves(of: mac).count == 1)
    }

    @Test func anInstallThatDoesNotRestartSaysSo() async throws {
        let updates = await makeUpdates(restartWait: .milliseconds(200))
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)

        let result = try await updates.update(machine: "mac", label: nil, install: true)

        #expect(result.outcome == .notRestarted)
        #expect(result.text.description.contains("did not restart"))
    }

    // The restart takes softwareupdate with it: the agent that comes back holds no such program.
    @Test func followsARestartThatTakesTheProgram() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)
        agent.endless = [Self.program]

        let job = Task { try await updates.update(machine: "mac", label: nil, install: true) }
        try await eventually { agent.startedProcesses.count == 1 }
        agent.end(agent.startedProcesses[0], exitCode: 0, output: Data(Self.offered.utf8))
        try await eventually { agent.startedProcesses.count == 2 }
        agent.operatingSystem = "macOS 27.2"
        agent.restartAgent()
        agent.reconnect()
        let result = try await job.value

        #expect(result.outcome == .updated(to: try #require(MacOSVersion("27.2"))))
        #expect(result.snapshot?.name == "Before macOS 27.2")
    }

    // The watch leaves a machine alone while Update macOS… works on it.
    @Test func oneUpdateAtATime() async throws {
        let updates = await makeUpdates()
        let mac = try await macOS()
        try await library.setPassword(Self.password, of: mac)
        try await run(mac)
        agent.endless = [Self.program]

        let job = Task { try await updates.update(machine: "mac", label: nil, install: true) }
        try await eventually { agent.startedProcesses.count == 1 }
        await #expect(throws: ServiceError.macOSUpdate(machine: "mac", .updating)) {
            try await updates.update(machine: "mac", label: nil, install: false)
        }
        await advance(3 * 60, updates)
        #expect(agent.startedProcesses.count == 1, "the watch did not list")
        // The listing ends; the install runs, and its restart is no hang for the watchdog.
        agent.end(agent.startedProcesses[0], exitCode: 0, output: Data(Self.offered.utf8))
        try await eventually { agent.startedProcesses.count == 2 }
        await #expect(throws: ServiceError.macOSUpdate(machine: "mac", .updating)) {
            try await supervisor.restartForWatchdog(mac) {}
        }
        await #expect(throws: ServiceError.macOSUpdate(machine: "mac", .updating)) {
            try await supervisor.stopForWatchdog(mac)
        }
        // Nor is it a hang to notify (ADR-0110).
        let notices = SupervisorNoticeSource(supervisor: supervisor, library: library, freeOverride: { nil })
        #expect(await notices.machines().first { $0.id == mac.id }?.isInstalling == true)
        job.cancel()
        _ = await job.result
        #expect(await !supervisor.isUpdatingMacOS(mac.id), "a cancel gives the machine back to the watchdog")
        #expect(await notices.machines().first { $0.id == mac.id }?.isInstalling == false)
    }

    @Test func runsAsAJobOfThePerson() async throws {
        let updates = await makeUpdates()
        let jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), macOSUpdates: updates)
        let mac = try await macOS()
        try await run(mac)

        let started = try await jobs.startJob(.updateMacOS(machine: "mac", label: nil, install: false), media: nil)
        #expect(started.kind == .updateMacOS && started.summary == "List the macOS updates of mac")
        var status = started
        while !status.state.isFinal {
            status = try await jobs.job(started.id, waiting: .seconds(1))
        }
        guard case .macOSUpdate(let result)? = status.result else {
            Issue.record("the job ended \(status.state): \(String(describing: status.failure))")
            return
        }
        #expect(result.update?.version == MacOSVersion("27.2"))
        #expect(try await saves(of: mac).isEmpty)
    }
}
