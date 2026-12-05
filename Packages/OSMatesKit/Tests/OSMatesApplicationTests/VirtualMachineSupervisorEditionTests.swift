import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0164: every start goes through one line. OSMates Free runs two machines at once: a third is refused once its own
// refusals pass, with Wait and the plans, or waits and starts when a place frees. Nothing that runs stops when the Mac
// turns Free, and a renewal hands the line on.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorEditionTests {
    static let ended = Date(timeIntervalSince1970: 1_796_083_200)

    let edition = FakeEditionSource(.free(.account))
    let clock = Locked(Date(timeIntervalSince1970: 1_795_000_000))
    let world: UpdateWorld

    init() {
        let clock = clock
        world = UpdateWorld(editions: .over(edition, now: { clock.value }))
    }

    func start(_ name: String, queue: Bool = false) async throws -> VirtualMachineStatus {
        try await world.supervisor.startMachine(named: name, options: StartOptions(queue: queue))
    }

    func status(_ name: String) async throws -> VirtualMachineStatus {
        try await world.supervisor.info(of: name).status
    }

    func launches(of machine: MachineConfiguration) -> Int {
        world.launcher.launched.filter { $0 == machine.id }.count
    }

    @discardableResult
    func running(_ names: String...) async throws -> [MachineConfiguration] {
        var machines: [MachineConfiguration] = []
        for (index, name) in names.enumerated() {
            let machine = try await world.createMachine(name)
            _ = try await world.run(machine, worker: Int32(7 + index))
            machines.append(machine)
        }
        return machines
    }

    @discardableResult
    func macOS(_ name: String) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        machine.lastBuild = FakeInstalledApp.a
        try await world.store.update(machine)
        return machine
    }

    func limit(
        _ machine: String, _ running: [String], _ entitlement: Entitlement = .free(.account), canWait: Bool = true
    )
        -> ServiceError
    {
        .editionMachineLimit(machine: machine, running: running, entitlement, canWait: canWait)
    }

    // MARK: - The limit and Wait

    // ADR-0233: a creation's start waits in line as Wait does, and its client reads the wait.
    @Test func aCreationsStartWaitsForAPlaceAndItsClientSaysSo() async throws {
        try await running("dev1", "dev2")
        var request = MachineRequest(
            name: "dev3", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.start = CreationStart(opensWindow: false)

        let dev3 = try await world.supervisor.createMachine(request)

        #expect(launches(of: dev3) == 0)
        let report = await CreationStartReport.read(dev3.id, in: world.supervisor)
        #expect(
            report?.sentence(showing: "vm_info").description
                == "It starts once it can: waiting for dev1 or dev2 to stop.")
        let refused = try await world.supervisor.events(after: nil, of: "dev3", waiting: .zero).filter {
            $0.kind.encodedCase == .notStartedWhenReady
        }
        #expect(refused.isEmpty)
    }

    @Test func aThirdMachineIsRefusedBeforeItLaunchesWithWaitAndThePlans() async throws {
        try await running("dev1", "dev2")
        let dev3 = try await world.createMachine("dev3")

        await #expect(throws: limit("dev3", ["dev1", "dev2"])) { try await start("dev3") }

        #expect(launches(of: dev3) == 0)
        let explanation = limit("dev3", ["dev1", "dev2"]).explanation
        #expect(explanation.kind == .temporary)
        #expect(explanation.code == "editionMachineLimit")
        #expect(
            explanation.actions == [.start(machine: "dev3", withoutNetwork: false, queue: true), .openPage(.plans)])
        #expect(
            explanation.problem.description
                == "dev3 can't start while dev1 and dev2 run: OSMates Free runs two machines at once.")
    }

    @Test func aStartThatWaitsStartsOnceOneStopsAndOnlyThen() async throws {
        let machines = try await running("dev1", "dev2")
        let dev3 = try await world.createMachine("dev3")
        let dev4 = try await world.createMachine("dev4")

        let waiting = try await start("dev3", queue: true)
        _ = try await start("dev4", queue: true)
        let again = try await start("dev3")

        #expect(waiting.state == .starting)
        #expect(
            waiting.startWait
                == StartWait(
                    limit: .edition, running: ["dev1", "dev2"], place: 1, since: waiting.startWait?.since ?? .now))
        #expect(waiting.detail == "Waiting for dev1 or dev2 to stop: OSMates Free runs two machines at once")
        #expect(again.startWait?.place == 1, "a start of a waiting machine returns its wait")
        #expect(try await status("dev4").startWait?.place == 2)
        // The line looks again every second, and frees nothing while both run.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(launches(of: dev3) == 0 && launches(of: dev4) == 0)

        try await world.supervisor.report(.stopped, detail: nil, for: machines[0].id)

        try await eventually(timeout: .seconds(20)) { launches(of: dev3) == 1 }
        #expect(launches(of: dev4) == 0)
        #expect(try await status("dev4").startWait?.place == 1)
        #expect(try await status("dev3").startWait == nil)
    }

    // Clones, temporary clones and sandboxes are machines like any other: their starts go through the same line.
    @Test func aCloneAndAJobsStartWaitInTheSameLine() async throws {
        let machines = try await running("dev1", "dev2")
        try await world.createMachine("base")
        let clone = try await world.supervisor.clone(CloneRequest(source: "base", name: "base-copy"))

        await #expect(throws: limit("base-copy", ["dev1", "dev2"])) { try await start("base-copy") }
        let job = try await world.jobs.startJob(
            .startMachine(name: "base-copy", readiness: .running, options: StartOptions(queue: true)))
        try await eventually(timeout: .seconds(20)) {
            let progress = try await world.jobs.job(job.id, waiting: .zero).progress
            return progress?.message.description.hasPrefix("Waiting for dev1 or dev2 to stop") == true
        }
        #expect(launches(of: clone) == 0)

        try await world.supervisor.report(.stopped, detail: nil, for: machines[1].id)

        try await eventually(timeout: .seconds(20)) { launches(of: clone) == 1 }
    }

    @Test func aMachineFromASpecFileIsRefusedAndCannotWait() async throws {
        try await running("dev1", "dev2")
        let spec = Fixtures.spec()

        await #expect(throws: limit(spec.name, ["dev1", "dev2"], canWait: false)) {
            try await world.supervisor.start(spec)
        }
        #expect(world.launcher.launched.filter { $0 == spec.id }.isEmpty)
        #expect(
            limit(spec.name, ["dev1", "dev2"], canWait: false).explanation.actions == [
                .openPage(.plans), .accountSettings,
            ])
    }

    // Pro would not lift the framework's limit, so a macOS machine past it hears of that one.
    @Test func aMacOSStartPastTheFrameworkHearsTheFrameworksLimit() async throws {
        edition.set(.pro())
        let mac1 = try await macOS("mac1")
        let mac2 = try await macOS("mac2")
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        try await macOS("mac3")
        edition.set(.free(.account))

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true)
        ) { try await start("mac3") }
    }

    // A creation's installation holds a place as a start does, and waits for one with its step.
    @Test func aCreationsInstallationWaitsForThePlaceItNeeds() async throws {
        let machines = try await running("dev1", "dev2")
        let job = try await world.jobs.startJob(
            .createMachine(
                MachineRequest(
                    name: "mac9", image: RestoreImage.catalogID, cpuCount: 2, memorySize: 4 << 30,
                    diskSize: 64 << 30, password: "secret-pw")))
        try await eventually(timeout: .seconds(20)) {
            try await world.jobs.job(job.id, waiting: .zero).progress?.step == .waitingForMachine
        }
        #expect(world.launcher.launched.count == 2)

        try await world.supervisor.report(.stopped, detail: nil, for: machines[0].id)

        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 3 }
    }

    // A restart keeps the run's place from its stop to its start, so a third machine can't take it meanwhile.
    @Test func aRestartKeepsItsPlace() async throws {
        let dev1 = try await world.createMachine("dev1")
        let control = try await world.run(dev1, worker: 7)
        try await running("dev2")
        try await world.createMachine("dev3")
        world.shutsDown(dev1, through: control)

        let restart = Task { try await world.supervisor.restartMachine(named: "dev1") }
        try await eventually(timeout: .seconds(20)) { try await status("dev1").state == .stopped }

        await #expect(throws: limit("dev3", ["dev1", "dev2"])) { try await start("dev3") }
        world.launcher.exit(7)
        #expect(try await restart.value.state == .starting)
        #expect(launches(of: dev1) == 2)
    }

    // The update stopped them, so its bring-back takes back their places.
    @Test func anUpdatesBringBackStartsPastTheLimit() async throws {
        try await running("dev1", "dev2")
        let dev3 = try await world.createMachine("dev3")
        try await world.store.setAfterUpdate(
            AfterUpdate(action: .start, version: "0.1.0", signature: "cccc3333", opensWindow: false), of: dev3.id)

        #expect(try await start("dev3").state == .starting)
        #expect(launches(of: dev3) == 1)
    }

    // MARK: - Lapse and renewal

    @Test func nothingThatRunsStopsWhenTheMacTurnsFree() async throws {
        edition.set(.pro())
        let machines = try await running("dev1", "dev2", "dev3")
        try await world.createMachine("dev4")
        let lapsed = Entitlement.free(.account, lapse: .ended(on: Self.ended))
        edition.set(lapsed)

        for name in ["dev1", "dev2", "dev3"] {
            #expect(try await status(name).state == .running)
        }
        await #expect(throws: limit("dev4", ["dev1", "dev2", "dev3"], lapsed)) { try await start("dev4") }
        try await world.supervisor.report(.stopped, detail: nil, for: machines[0].id)
        await #expect(throws: limit("dev4", ["dev2", "dev3"], lapsed)) { try await start("dev4") }
        try await world.supervisor.report(.stopped, detail: nil, for: machines[1].id)

        #expect(try await start("dev4").state == .starting)
        let explanation = limit("dev4", ["dev2", "dev3"], lapsed).explanation
        #expect(explanation.actions == [.start(machine: "dev4", withoutNetwork: false, queue: true), .accountSettings])
        #expect(
            explanation.problem.description.hasSuffix("This Mac runs OSMates Free: its license ended on 2026-12-01."))
    }

    // The account's word holds until its date; past it the Mac runs Free at its next check, with no timer.
    @Test func theAccountsWordRunningOutLimitsTheNextStart() async throws {
        let validThrough = clock.value.addingTimeInterval(3600)
        edition.set(.pro(validThrough: validThrough))
        try await running("dev1", "dev2")
        try await world.createMachine("dev3")
        try await world.createMachine("dev4")
        #expect(try await start("dev3").state == .starting)

        clock.withLock { $0 = validThrough.addingTimeInterval(1) }

        let lapsed = Entitlement.free(.account, lapse: .unconfirmed(since: validThrough))
        await #expect(throws: limit("dev4", ["dev1", "dev2", "dev3"], lapsed)) { try await start("dev4") }
        #expect(try await status("dev3").state == .starting, "the start that began goes on")
    }

    @Test func aRenewalStartsWhatWaitsWithoutAStop() async throws {
        try await running("dev1", "dev2")
        let dev3 = try await world.createMachine("dev3")
        _ = try await start("dev3", queue: true)

        edition.set(.pro())

        try await eventually(timeout: .seconds(20)) { launches(of: dev3) == 1 }
    }

    // The line's own check sleeps on a clock that never moves here, so only the change hands the start on.
    @Test func aChangeHandsOnWaitingStarts() async throws {
        let check = ManualClock()
        var timing = UpdateWorld.timing
        timing.queueWatchClock = check
        let clock = clock
        let world = UpdateWorld(timing: timing, editions: .over(edition, now: { clock.value }))
        for (index, name) in ["dev1", "dev2"].enumerated() {
            _ = try await world.run(try await world.createMachine(name), worker: Int32(7 + index))
        }
        let dev3 = try await world.createMachine("dev3")
        let waiting = try await world.supervisor.startMachine(named: "dev3", options: StartOptions(queue: true))
        #expect(waiting.startWait?.place == 1)
        try await eventually(timeout: .seconds(20)) { check.sleepers == 1 }
        edition.set(.pro())

        await world.supervisor.editionChanged()

        try await eventually(timeout: .seconds(20)) { world.launcher.launched.contains(dev3.id) }
        #expect(try await world.supervisor.info(of: "dev3").status.startWait == nil)
    }

    @Test func aChangeToFreeStopsNothingAndKeepsTheLine() async throws {
        let check = ManualClock()
        var timing = UpdateWorld.timing
        timing.queueWatchClock = check
        let clock = clock
        let world = UpdateWorld(timing: timing, editions: .over(edition, now: { clock.value }))
        edition.set(.pro())
        var machines: [MachineConfiguration] = []
        for (index, name) in ["dev1", "dev2", "dev3"].enumerated() {
            machines.append(try await world.createMachine(name))
            _ = try await world.run(machines[index], worker: Int32(7 + index))
        }
        let dev4 = try await world.createMachine("dev4")
        func runs() async throws -> Bool {
            var states: [VirtualMachineState] = []
            for name in ["dev1", "dev2", "dev3"] {
                states.append(try await world.supervisor.info(of: name).status.state)
            }
            return states == [.running, .running, .running]
        }

        edition.set(.free(.account, lapse: .macLimit(holders: ["Build Mac", "Studio"])))
        await world.supervisor.editionChanged()

        #expect(try await runs())
        let waiting = try await world.supervisor.startMachine(named: "dev4", options: StartOptions(queue: true))
        #expect(waiting.startWait?.place == 1)
        try await eventually(timeout: .seconds(20)) { check.sleepers == 1 }

        edition.set(.free(.account, lapse: .removedFromAccount(on: Self.ended)))
        let reads = edition.reads
        await world.supervisor.editionChanged()

        try await eventually(timeout: .seconds(20)) { edition.reads > reads }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await runs())
        #expect(!world.launcher.launched.contains(dev4.id))
        #expect(try await world.supervisor.info(of: "dev4").status.startWait?.place == 1)
        try await world.supervisor.report(.stopped, detail: nil, for: machines[0].id)
        try await world.supervisor.report(.stopped, detail: nil, for: machines[1].id)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.contains(dev4.id) }
    }

    // A source that fails leaves the Mac Free, and what waits stays in line.
    @Test func aSourceThatFailsKeepsTheLimit() async throws {
        edition.set(.pro())
        try await running("dev1", "dev2")
        try await world.createMachine("dev3")
        edition.fail(with: ServiceError.storageFailed("unreadable"))

        await #expect(throws: limit("dev3", ["dev1", "dev2"], .free(.account, lapse: .unreadable))) {
            try await start("dev3")
        }
    }

    // MARK: - Gates

    @Test func turningOnAProSettingIsRefusedAndTurningItOffNeverIs() async throws {
        try await world.createMachine("dev")
        let lapsed = Entitlement.free(.account, lapse: .ended(on: Self.ended))
        edition.set(lapsed)

        for change in [MachineSettingChange.keepsMacAwake(true), .startsAtLogin(true), .watchdog(true)] {
            let feature = try #require(change.editionUse?.feature)
            await #expect(throws: ServiceError.editionRequired(feature, lapsed)) {
                try await world.supervisor.change(change, of: "dev")
            }
        }
        for change in [MachineSettingChange.keepsMacAwake(false), .startsAtLogin(false), .watchdog(false)] {
            _ = try await world.supervisor.change(change, of: "dev")
        }
        edition.set(.pro())
        for change in [MachineSettingChange.keepsMacAwake(true), .startsAtLogin(true), .watchdog(true)] {
            _ = try await world.supervisor.change(change, of: "dev")
        }
        let dev = try await world.library.machine(named: "dev")
        #expect(dev.keepsMacAwake == true && dev.startsAtLogin == true && dev.watchdog == true)
    }

    // A run keeps the Mac awake as its machine is set to while the edition has it; the setting stays for a renewal.
    @Test func aStartWithoutTheEditionLetsTheMacSleepAndKeepsTheSetting() async throws {
        edition.set(.pro())
        let dev = try await world.createMachine("dev")
        _ = try await world.supervisor.change(.keepsMacAwake(true), of: "dev")
        edition.set(.free(.account, lapse: .ended(on: Self.ended)))

        _ = try await start("dev")
        let assignment = try await world.supervisor.checkIn(dev.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: dev.id)

        #expect(assignment.spec.keepsMacAwake == nil)
        #expect(try await status("dev").detail?.contains(VirtualMachineSupervisor.awakeNeedsPro) == true)
        #expect(try await world.library.machine(named: "dev").keepsMacAwake == true)
    }

    @Test func aRunThatKeepsTheMacAwakeKeepsItThroughALapse() async throws {
        edition.set(.pro())
        let dev = try await world.createMachine("dev")
        _ = try await world.supervisor.change(.keepsMacAwake(true), of: "dev")
        _ = try await start("dev")
        let assignment = try await world.supervisor.checkIn(dev.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: dev.id)

        edition.set(.free(.account, lapse: .ended(on: Self.ended)))

        #expect(assignment.spec.keepsMacAwake == true)
        #expect(try await status("dev").state == .running)
    }

    @Test func theWatchdogRestartsNothingWithoutTheEdition() async throws {
        let lapsed = Entitlement.free(.account, lapse: .unconfirmed(since: Self.ended))
        edition.set(lapsed)
        let dev = try await world.createMachine("dev")
        let control = try await world.run(dev, worker: 7)

        await #expect(throws: ServiceError.editionRequired(.watchdog, lapsed)) {
            _ = try await world.supervisor.restartForWatchdog(dev) {}
        }
        await #expect(throws: ServiceError.editionRequired(.watchdog, lapsed)) {
            try await world.supervisor.stopForWatchdog(dev)
        }
        #expect(control.stopCount == 0)
        #expect(try await status("dev").state == .running)
    }

    @Test func aSandboxNeedsTheEditionAndAPlainCloneDoesNot() async throws {
        try await world.createMachine("dev")

        await #expect(throws: ServiceError.editionRequired(.agentSandbox, .free(.account))) {
            try await world.supervisor.clone(
                CloneRequest(source: "dev", name: "dev-sandbox", preset: .agentSandbox))
        }
        _ = try await world.supervisor.clone(CloneRequest(source: "dev", name: "dev-copy"))
        #expect(try await world.library.machines().map(\.name).sorted() == ["dev", "dev-copy"])
    }

    @Test func startAtLoginStartsNothingWithoutTheEditionAndKeepsTheSetting() async throws {
        var dev = try await world.createMachine("dev")
        dev.startsAtLogin = true
        try await world.store.update(dev)
        let starts = LoginStarts(
            supervisor: world.supervisor, library: world.library,
            host: HostCapacity(
                processorCount: 10, memorySize: 24 << 30,
                virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30))),
            gate: world.gate, afterStartup: {})

        await starts.request().value

        #expect(world.launcher.launched.isEmpty)
        let refusals = try await world.supervisor.events(after: nil, of: "dev", waiting: .zero).compactMap { event in
            if case .notStartedAtLogin(let explanation) = event.kind { explanation } else { nil }
        }
        #expect(refusals == [ServiceError.editionRequired(.startAtLogin, .free(.account)).explanation])
        #expect(try await world.library.machine(named: "dev").startsAtLogin == true)
    }
}
