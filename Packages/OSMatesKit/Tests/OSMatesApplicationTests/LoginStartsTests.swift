import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0123 points 8 to 11: after osmatesd's own start, a login starts the machines set to start at login one at a time
// in name order, without a window, through startMachine, and tells the person of each it leaves out. A Free Mac does,
// as every edition does (ADR-0238).
@Suite(.timeLimit(.minutes(1))) struct LoginStartsTests {
    let world = UpdateWorld(editions: .over(FakeEditionSource(.free(.account))))
    let assignments = Locked<[String: MachineAssignment]>([:])
    static let host = HostCapacity(
        processorCount: 10, memorySize: 24 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))

    enum Run: Sendable {
        case runs
        case fails
        case returnsSuspended
        case keepsStarting
    }

    func starts(
        startWait: Duration = .seconds(5), retryAfter: Duration = .milliseconds(50),
        afterStartup: @escaping @Sendable () async -> Void = {}
    ) -> LoginStarts {
        LoginStarts(
            supervisor: world.supervisor, library: world.library, host: Self.host, gate: world.gate,
            afterStartup: afterStartup,
            timing: LoginStarts.Timing(startWait: startWait, retryAfter: retryAfter, poll: .milliseconds(10)))
    }

    @discardableResult
    func machine(_ name: String, memory: UInt64 = 2 << 30, on: Bool = true) async throws -> MachineConfiguration {
        var machine = try await world.createMachine(name, memory: memory)
        machine.startsAtLogin = on ? true : nil
        try await world.store.update(machine)
        return machine
    }

    // Each launch's worker checks in, then does what `run` says for the machine's attempt, after `delay`.
    func workers(delay: Duration = .zero, _ run: @escaping @Sendable (String, Int) -> Run = { _, _ in .runs })
        -> Task<Void, any Error>
    {
        let (supervisor, launcher, assignments) = (world.supervisor, world.launcher, assignments)
        return Task {
            var seen = 0
            var attempts: [VirtualMachineID: Int] = [:]
            while !Task.isCancelled {
                let launched = launcher.launched
                while seen < launched.count {
                    let id = launched[seen]
                    seen += 1
                    attempts[id, default: 0] += 1
                    let worker = FakeWorkerLauncher.firstWorker
                    guard
                        let assignment = try? await supervisor.checkIn(
                            id, worker: worker, control: FakeMachineControl())
                    else { continue }
                    let name = assignment.spec.name
                    assignments.withLock { $0[name] = assignment }
                    try await Task.sleep(for: delay)
                    switch run(name, attempts[id] ?? 1) {
                    case .runs:
                        try? await supervisor.report(.running, detail: nil, for: id)
                    case .fails:
                        try? await supervisor.report(.failed, detail: "the guest did not boot", for: id)
                    case .returnsSuspended:
                        try? await supervisor.report(
                            WorkerReport(
                                .suspended, detail: "not restored", worker: worker, restoreFailure: "invalid argument",
                                suspension: UpdateWorld.suspension),
                            for: id)
                    case .keepsStarting:
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    func leftOut(_ name: String) async throws -> [Explanation] {
        try await world.supervisor.events(after: nil, of: name, waiting: .zero).compactMap {
            if case .notStartedAtLogin(let explanation) = $0.kind { explanation } else { nil }
        }
    }

    func state(_ name: String) async throws -> VirtualMachineState {
        try await world.supervisor.info(of: name).status.state
    }

    func launches(_ machine: MachineConfiguration) -> Int {
        world.launcher.launched.filter { $0 == machine.id }.count
    }

    @Test func startsOnlyMachinesThatStartAtLogin() async throws {
        let a = try await machine("a")
        let b = try await machine("b", on: false)
        let c = try await machine("c")
        await world.store.suspend(c.id, UpdateWorld.suspension)
        let running = workers()
        defer { running.cancel() }

        await starts().request().value

        #expect(world.launcher.launched == [a.id, c.id])
        #expect(launches(b) == 0)
        #expect(try await state("b") == .stopped)
        let first = try #require(assignments.withLock { $0["a"] })
        let resumed = try #require(assignments.withLock { $0["c"] })
        #expect(!first.opensWindow && !resumed.opensWindow, "without a window")
        #expect(first.spec.savedState == nil, "a stopped machine boots")
        #expect(resumed.spec.savedState == .suspension, "a suspended one resumes")
        #expect(first.spec.network != nil, "with the network its configuration has")
        #expect(try await state("a") == .running)
        #expect(try await state("c") == .running)
        #expect(try await leftOut("a").isEmpty)
        #expect(try await leftOut("c").isEmpty)
    }

    @Test func startsOneAtATimeInNameOrder() async throws {
        let late = try await machine("m10")
        let early = try await machine("m9")
        let launchedWhileStarting = Locked<[Int]>([])
        let launcher = world.launcher
        let running = workers(delay: .milliseconds(150)) { _, _ in
            launchedWhileStarting.withLock { $0.append(launcher.launched.count) }
            return .runs
        }
        defer { running.cancel() }

        await starts().request().value

        #expect(world.launcher.launched == [early.id, late.id])
        #expect(launchedWhileStarting.withLock { $0 } == [1, 2], "the next waits for the one before to run")
    }

    @Test func skipsRunningMarkedHeldTemporaryAndOwnedMachines() async throws {
        let running = try await machine("running")
        _ = try await world.run(running)
        let marked = try await machine("marked")
        try await world.store.setAfterUpdate(
            AfterUpdate(action: .start, version: "0.1.0", signature: "cccc3333", opensWindow: false), of: marked.id)
        let held = try await machine("held")
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)"), at: world.library.machineLock(of: held.id))
        var temporary = try await machine("temporary")
        temporary.isEphemeral = true
        try await world.store.update(temporary)
        var owned = try await machine("owned")
        owned.owner = MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 4242))
        try await world.store.update(owned)

        await starts().request().value

        #expect(world.launcher.launched == [running.id], "only the earlier start")
        for name in ["running", "marked", "held", "temporary", "owned"] {
            #expect(try await leftOut(name).isEmpty, "\(name) is skipped silently")
        }
    }

    @Test func waitsForTheStartTask() async throws {
        try await machine("dev")
        let (started, release) = AsyncStream.makeStream(of: Void.self)
        let running = workers()
        defer { running.cancel() }

        let round = await starts(afterStartup: {
            for await _ in started { return }
        }).request()
        try await Task.sleep(for: .milliseconds(100))
        #expect(world.launcher.launched.isEmpty, "the trash, the rejoins, the creations and the bring back first")
        release.yield()
        await round.value

        #expect(world.launcher.launched.count == 1)
    }

    @Test func anOutdatedOsmatesdStartsNothing() async throws {
        try await machine("dev")
        world.update()

        await starts().request().value

        #expect(world.launcher.launched.isEmpty)
        #expect(try await leftOut("dev").isEmpty)
    }

    @Test func startsTheFirstMachineWhateverItsMemory() async throws {
        let big = try await machine("big", memory: 22 << 30)
        let running = workers()
        defer { running.cancel() }

        await starts().request().value

        #expect(world.launcher.launched == [big.id])
        #expect(try await leftOut("big").isEmpty)
    }

    @Test func leavesOutASecondMachineThatLeavesTheMacLittleMemory() async throws {
        let first = try await machine("a", memory: 16 << 30)
        let second = try await machine("b", memory: 8 << 30)
        let running = workers()
        defer { running.cancel() }

        await starts().request().value

        #expect(world.launcher.launched == [first.id] && launches(second) == 0)
        #expect(
            try await leftOut("b")
                == [StartAtLogin.memoryRefusal(name: "b", running: 16 << 30, host: Self.host.memorySize)])
    }

    // What runs before the round counts as what the round started does: this osmatesd's workers and another build's.
    @Test func weighsMachinesThatRanBeforeTheLogin() async throws {
        let before = try await machine("a", memory: 16 << 30, on: false)
        _ = try await world.run(before)
        let candidate = try await machine("b", memory: 8 << 30)

        await starts().request().value

        #expect(launches(candidate) == 0)
        #expect(
            try await leftOut("b")
                == [StartAtLogin.memoryRefusal(name: "b", running: 16 << 30, host: Self.host.memorySize)])
    }

    @Test func weighsAWorkerOfAnotherBuild() async throws {
        let other = try await machine("a", memory: 16 << 30, on: false)
        await world.supervisor.announce(
            ForeignWorker(
                machine: other.id, name: other.name, pid: 900, version: "0.1.0", signature: "cccc3333",
                engineRevision: "e1", state: .running, engine: false, memory: other.memorySize, refusal: nil),
            control: FakeForeignControl())
        let candidate = try await machine("b", memory: 8 << 30)

        await starts().request().value

        #expect(world.launcher.launched.isEmpty && launches(candidate) == 0)
        #expect(
            try await leftOut("b")
                == [StartAtLogin.memoryRefusal(name: "b", running: 16 << 30, host: Self.host.memorySize)])
    }

    @Test func weighsWhatStartedBeforeTheSecondTry() async throws {
        let late = try await machine("late", memory: 8 << 30)
        try await machine("big", memory: 16 << 30, on: false)
        let running = workers { name, attempt in name == "late" && attempt == 1 ? .fails : .runs }
        defer { running.cancel() }

        let round = await starts(retryAfter: .seconds(1)).request()
        try await eventually(timeout: .seconds(20)) { try await state("late") == .failed }
        _ = try await world.supervisor.startMachine(named: "big", options: StartOptions(opensWindow: false))
        await round.value

        #expect(launches(late) == 1, "no second launch")
        #expect(
            try await leftOut("late")
                == [StartAtLogin.memoryRefusal(name: "late", running: 16 << 30, host: Self.host.memorySize)])
    }

    @Test func leavesOutAThirdMacOSMachine() async throws {
        var macs: [MachineConfiguration] = []
        for (index, name) in ["mac1", "mac2", "mac3"].enumerated() {
            var mac = MachineConfiguration(
                name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
                display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
            mac.lastBuild = FakeInstalledApp.a
            mac.startsAtLogin = index == 2 ? true : nil
            try await world.store.update(mac)
            macs.append(mac)
        }
        _ = try await world.run(macs[0], worker: 7)
        _ = try await world.run(macs[1], worker: 8)

        await starts().request().value

        #expect(launches(macs[2]) == 0)
        #expect(try await state("mac3") == .stopped, "not waiting in the line")
        #expect(
            try await leftOut("mac3") == [
                ServiceError.macOSMachineLimit(
                    machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true
                ).explanation
            ])
    }

    // ADR-0132: a refusal before the worker is told once, with the model's words, and not tried again.
    @Test func aMachineThisMacCannotRunIsToldAndTheNextStarts() async throws {
        var mac = MachineConfiguration(
            name: "a-mac", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        mac.lastBuild = FakeInstalledApp.a
        mac.startsAtLogin = true
        try await world.store.update(mac)
        let next = try await machine("b")
        world.restoreImages.setHardwareModelRuns(false)
        let running = workers()
        defer { running.cancel() }

        await starts(retryAfter: .milliseconds(50)).request().value

        #expect(world.launcher.launched == [next.id])
        #expect(try await state("b") == .running)
        #expect(
            try await leftOut("a-mac") == [
                ServiceError.hardwareModelUnsupported(machine: "a-mac", installedOn: nil, runningOn: "27.0.1 (26A434)")
                    .explanation
            ])
        #expect(world.restoreImages.hardwareModelsAsked.count == 1, "asked once, not tried again")
    }

    @Test func triesAMachineThatDidNotStartOnceMore() async throws {
        let late = try await machine("late")
        let failing = try await machine("failing")
        let suspended = try await machine("suspended")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)
        let running = workers { name, attempt in
            switch name {
            case "late": attempt == 1 ? .fails : .runs
            case "failing": .fails
            default: .returnsSuspended
            }
        }
        defer { running.cancel() }

        await starts(retryAfter: .milliseconds(400)).request().value

        #expect(launches(late) == 2 && launches(failing) == 2 && launches(suspended) == 2)
        let launched = world.launcher.launchInstants
        try #require(launched.count == 6)
        // The round's last start is taken just before its launch, so the gap can fall short of retryAfter by that hop.
        #expect(launched[3] - launched[2] >= .milliseconds(300), "retryAfter after the round's last start")
        #expect(try await state("late") == .running)
        #expect(try await leftOut("late").isEmpty)
        let failed = try await leftOut("failing")
        #expect(failed.count == 1)
        #expect(failed.first?.description == "failing is failed after two starts at login: the guest did not boot.")
        let notRestored = try #require(try await world.supervisor.info(of: "suspended").status.lastFailure)
        #expect(try await leftOut("suspended") == [notRestored])
    }

    @Test func reportsAMachineStillStarting() async throws {
        let slow = try await machine("slow")
        let running = workers { _, _ in .keepsStarting }
        defer { running.cancel() }

        await starts(startWait: .milliseconds(200)).request().value

        #expect(launches(slow) == 1, "not started again")
        let reported = try await leftOut("slow")
        #expect(reported.count == 1)
        #expect(reported.first?.problem.description.hasPrefix("slow is still starting") == true)
        #expect(reported.first?.kind == .temporary)
    }

    @Test func refusesAfterAFailedSnapshotOnAnotherVersion() async throws {
        var machine = try await machine("dev")
        machine.lastBuild = FakeInstalledApp.b
        try await world.store.update(machine)
        await world.store.failSnapshotStaging(with: ServiceError.storageFailed("the clone of disk.img failed"))

        await starts().request().value

        #expect(world.launcher.launched.isEmpty)
        let reported = try await leftOut("dev")
        #expect(reported.count == 1 && reported.first?.code == "snapshotFailed", "\(reported)")
        #expect(try await world.library.machine(named: "dev").lastBuild?.isIdentical(to: FakeInstalledApp.b) == true)
    }

    @Test func savesFirstOnAnotherVersion() async throws {
        var machine = try await machine("dev")
        machine.lastBuild = FakeInstalledApp.b
        try await world.store.update(machine)
        let running = workers()
        defer { running.cancel() }

        await starts().request().value

        let saved = try await world.library.snapshots(of: machine).filter { $0.origin.kind == .beforeUpdate }
        #expect(saved.map(\.name) == ["Before OSMates 0.2.0"])
        #expect(world.launcher.launched == [machine.id])
    }

    @Test func aRequestDuringARoundJoinsIt() async throws {
        let machine = try await machine("dev")
        let running = workers(delay: .milliseconds(100))
        defer { running.cancel() }
        let rounds = Locked(0)
        let starts = starts(afterStartup: { rounds.withLock { $0 += 1 } })

        let first = await starts.request()
        let second = await starts.request()
        await first.value
        await second.value

        #expect(first == second)
        #expect(rounds.withLock { $0 } == 1)
        #expect(world.launcher.launched == [machine.id])
    }

    // ADR-0123 point 8: a start the person or an agent has under way, before its launch, when the round comes to the
    // machine holds the machine's turn and launches it; the round leaves the machine to it.
    @Test func leavesAMachineAnotherStartLaunches() async throws {
        var machine = try await machine("dev")
        machine.lastBuild = FakeInstalledApp.b
        try await world.store.update(machine)
        let running = workers()
        defer { running.cancel() }
        await world.store.holdStaging()
        let supervisor = world.supervisor
        let person = Task {
            try await supervisor.startMachine(named: "dev", options: StartOptions(opensWindow: false))
        }
        try await eventually(timeout: .seconds(20)) { await world.store.heldStagingCount == 1 }

        let round = await starts().request()
        // The round's checks see no record yet, and its start waits for the machine's turn.
        try await Task.sleep(for: .milliseconds(200))
        await world.store.releaseStaging()
        _ = try await person.value
        await round.value

        #expect(world.launcher.launched == [machine.id])
        #expect(try await leftOut("dev").isEmpty)
    }

    @Test func theRoundRunsAtUserInitiatedPriority() async throws {
        try await machine("dev")
        let running = workers()
        defer { running.cancel() }
        let starts = starts()

        let round = await Task(priority: .low) { await starts.request() }.value
        await round.value

        #expect(world.launcher.launchPriorities == [.userInitiated])
    }
}
