import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// ADR-0093 points 5 to 7: an osmatesd whose bundle was replaced launches nothing, serves what it runs, drains what the
// new app chose and exits once nothing holds the update.
@Suite(.timeLimit(.minutes(1))) struct HostUpdateTests {
    let world = UpdateWorld()

    @Test func servesWhileTheBundleIsItsOwn() async throws {
        let host = world.host()
        _ = try await world.createMachine()

        #expect(await host.identity().phase == .serving)
        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        #expect(world.launcher.launched.count == 1)
    }

    @Test func anOutdatedDaemonRefusesEveryLaunchBeforeItsSideEffects() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let suspended = try await world.createMachine("held")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)
        _ = try await world.supervisor.createSnapshot(of: "held", named: "memory", includingMemory: true)
        let seeds = await world.store.rewrittenSeeds
        world.update()
        #expect(await host.identity().phase == .outdated)

        func refused(_ operation: () async throws -> Void) async {
            do {
                try await operation()
                Issue.record("an outdated osmatesd took it")
            } catch ServiceError.updatePending(let holders) {
                #expect(!holders.isEmpty)
            } catch {
                Issue.record("refused otherwise: \(error)")
            }
        }
        await refused { _ = try await world.supervisor.start(Fixtures.spec()) }
        await refused { _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions()) }
        await refused { _ = try await world.supervisor.startMachine(named: "held", options: StartOptions()) }
        await refused { _ = try await world.supervisor.revert("held", to: "memory") }
        await refused { _ = try await world.createMachine("new") }
        await refused { _ = try await world.supervisor.latestRestoreImage() }
        await refused {
            _ = try await world.supervisor.inspectDiskImage(try FakeHandedFiles.make(Data(), named: "disk.img"))
        }
        await refused { _ = try await world.supervisor.clone(CloneRequest(source: "dev", name: "copy")) }

        #expect(world.launcher.launched.isEmpty)
        #expect(try await world.supervisor.virtualMachines().map(\.name).sorted() == ["dev", "held"])
        #expect(await world.store.rewrittenSeeds == seeds)
        #expect(await world.store.reverts.isEmpty)
        #expect(await world.store.clones.isEmpty)
        #expect(await world.store.suspensions[suspended.id] == UpdateWorld.suspension)
        _ = machine
    }

    @Test func keepsServingRunningMachinesAndJobsWhileOutdated() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        world.update()
        #expect(await host.identity().phase == .outdated)

        _ = try await world.supervisor.screenshot(of: machine.id)
        let job = try await world.jobs.startJob(
            .snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)
        let status = try await world.jobs.job(job.id, waiting: .seconds(10))

        #expect(status.state == .succeeded)
        #expect(control.screenshots >= 1)
    }

    @Test func plansFromTheRunnersRefusals() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        control.suspendRefusalAnswer = .memoryRefused(.noControllerSeen)
        world.update()

        let plan = await host.plan()

        let item = try #require(plan.item(machine.id.description))
        #expect(item.kind == .machine && item.library && item.holds && item.memory == 2 << 30)
        #expect(item.refusal == SavedMemoryRefusal.noControllerSeen.description)
        #expect(item.engineRevision == FakeInstalledApp.a.engine)
        #expect(plan.offers(engineRevision: "e1").first?.choices == [.shutDown, .wait])
    }

    @Test func aCurrentDaemonPlansOnlyForeignMachines() async throws {
        let host = world.host()
        let own = try await world.createMachine()
        _ = try await world.run(own)
        let other = try await world.createMachine("other")
        await world.supervisor.announce(Self.foreign(other), control: FakeForeignControl())

        let plan = await host.plan()

        #expect(plan.phase == .serving)
        #expect(plan.items.map(\.name) == ["other"] && plan.items.first?.kind == .foreignMachine)
        #expect(plan.items.first?.build == "0.1.0 (cccc3333)")
    }

    // The app follows the machines back once none holds, so they wait to come back from the drain's start.
    @Test func aCurrentDaemonReportsTheMachinesItEndsAsWaitingToComeBack() async throws {
        let host = world.host()
        let other = try await world.createMachine("other")
        await world.supervisor.announce(Self.foreign(other), control: FakeForeignControl())

        _ = try await host.drain(
            [other.id.description: .suspend], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.a.signature)

        #expect(await host.bringBackStatus() == [BringBack(name: "other", step: .waiting)])
    }

    static func foreign(_ machine: MachineConfiguration, state: VirtualMachineState = .running) -> ForeignWorker {
        ForeignWorker(
            machine: machine.id, name: machine.name, pid: 900, version: "0.1.0", signature: "cccc3333",
            engineRevision: "e1", state: state, engine: false, memory: machine.memorySize, refusal: nil)
    }

    @Test func suspendsOneAtATimeInNameOrder() async throws {
        let host = world.host()
        let second = try await world.createMachine("b-second")
        let first = try await world.createMachine("a-first")
        let secondControl = try await world.run(second, worker: 8)
        let firstControl = try await world.run(first, worker: 7)
        let order = Mutex<[String]>([])
        let held = Mutex(true)
        let (store, supervisor) = (world.store, world.supervisor)
        firstControl.onSuspend = {
            order.withLock { $0.append("a-first") }
            Task {
                while held.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
                await store.suspend(first.id, UpdateWorld.suspension)
                try? await supervisor.report(
                    WorkerReport(.suspended, worker: 7, suspension: UpdateWorld.suspension), for: first.id)
            }
            return UpdateWorld.suspension
        }
        world.suspends(second, through: secondControl, worker: 8)
        secondControl.onSuspend = { [onSuspend = secondControl.onSuspend] in
            order.withLock { $0.append("b-second") }
            return try onSuspend()
        }
        world.update()

        _ = try await host.drain(
            [first.id.description: .suspend, second.id.description: .suspend],
            application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)
        try await eventually(timeout: .seconds(20)) { firstControl.suspendCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(secondControl.suspendCount == 0, "the second waits for the first")
        held.withLock { $0 = false }
        try await eventually(timeout: .seconds(20)) { await host.plan().phase == .ready }

        #expect(order.withLock { $0 } == ["a-first", "b-second"])
        #expect(await world.store.afterUpdates[first.id]?.action == .resume)
        #expect(await world.store.afterUpdates[second.id]?.action == .resume)
        let plan = await host.plan()
        #expect(plan.items.allSatisfy { $0.step == .suspended && !$0.holds })
    }

    @Test func shutsDownAndCancelsAtOnce() async throws {
        let host = world.host()
        let one = try await world.createMachine("one")
        let two = try await world.createMachine("two")
        let oneControl = try await world.run(one, worker: 7)
        let twoControl = try await world.run(two, worker: 8)
        oneControl.onStop = {}
        twoControl.onStop = {}
        oneControl.holdScreenshots()
        let job = try await world.jobs.startJob(
            .snapshot(machine: "one", name: nil, includingMemory: false), media: nil)
        try await eventually(timeout: .seconds(20)) { oneControl.screenshotsHeld > 0 }
        world.update()

        _ = try await host.drain(
            [one.id.description: .shutDown, two.id.description: .shutDown, job.id.description: .cancel],
            application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)

        try await eventually(timeout: .seconds(20)) { oneControl.stopCount == 1 && twoControl.stopCount == 1 }
        #expect(await world.store.afterUpdates[one.id]?.action == .start)
        oneControl.releaseScreenshots()
        try await eventually(timeout: .seconds(20)) {
            try await world.jobs.job(job.id, waiting: .zero).state == .cancelled
        }
    }

    // The mark keeps the run's window and network, which the next osmatesd starts it with (ADR-0093 points 4 and 10).
    @Test func aMarkKeepsTheRunsWindowAndNetwork() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine, options: StartOptions(opensWindow: false, withoutNetwork: true))
        control.onStop = {}
        world.update()

        _ = try await host.drain(
            [machine.id.description: .shutDown], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.b.signature)

        try await eventually(timeout: .seconds(20)) { control.stopCount == 1 }
        let mark = try #require(await world.store.afterUpdates[machine.id])
        #expect(mark.action == .start && mark.opensWindow == false && mark.withoutNetwork == true)
    }

    @Test func aMachineWaitsForTheJobOnItThatWaits() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        world.suspends(machine, through: control)
        control.holdScreenshots()
        let job = try await world.jobs.startJob(
            .snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)
        try await eventually(timeout: .seconds(20)) { control.screenshotsHeld > 0 }
        world.update()

        _ = try await host.drain(
            [machine.id.description: .suspend, job.id.description: .wait],
            application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)
        try await Task.sleep(for: .milliseconds(100))
        #expect(control.suspendCount == 0)

        control.releaseScreenshots()
        try await eventually(timeout: .seconds(20)) { control.suspendCount == 1 }
    }

    @Test func writesAfterUpdateBeforeEachStepAndRemovesItWhenTheStepFails() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        let store = world.store
        control.onSuspend = { throw ServiceError.cannotSuspend("dev", reason: "its save failed") }
        world.update()

        _ = try await host.drain(
            [machine.id.description: .suspend], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.b.signature)
        try await eventually(timeout: .seconds(20)) { await host.plan().item(machine.id.description)?.step == .failed }

        #expect(await store.afterUpdateChanges.map(\.action) == [.resume, nil])
        let item = try #require(await host.plan().item(machine.id.description))
        #expect(item.holds && item.reason?.contains("its save failed") == true)
        #expect(await host.plan().phase == .draining)
    }

    @Test func aFailedSuspendHoldsWithItsReasonAndTheDrainGoesOn() async throws {
        let host = world.host()
        let failing = try await world.createMachine("a-failing")
        let next = try await world.createMachine("b-next")
        let failingControl = try await world.run(failing, worker: 7)
        let nextControl = try await world.run(next, worker: 8)
        failingControl.onSuspend = { throw ServiceError.cannotSuspend("a-failing", reason: "it is shutting down") }
        world.suspends(next, through: nextControl, worker: 8)
        world.update()

        _ = try await host.drain(
            [failing.id.description: .suspend, next.id.description: .suspend],
            application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)

        try await eventually(timeout: .seconds(20)) { nextControl.suspendCount == 1 }
        try await eventually(timeout: .seconds(20)) { await host.plan().item(next.id.description)?.step == .suspended }
        #expect(await host.plan().item(failing.id.description)?.step == .failed)
    }

    @Test func aSecondDrainChangesUndoneItems() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        control.onStop = {}
        world.update()
        let application = world.app.launchPath.path(percentEncoded: false)

        _ = try await host.drain([machine.id.description: .wait], application: application, caller: "bbbb2222")
        try await Task.sleep(for: .milliseconds(50))
        #expect(control.stopCount == 0)
        _ = try await host.drain([machine.id.description: .shutDown], application: application, caller: "bbbb2222")

        try await eventually(timeout: .seconds(20)) { control.stopCount == 1 }
    }

    @Test func refusesNewJobsAndAutomaticSnapshotsWhileDraining() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        world.update()
        _ = try await world.jobs.startJob(.snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)

        _ = try await host.drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)

        await #expect(throws: ServiceError.self) {
            _ = try await world.jobs.startJob(.snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)
        }
        #expect(!world.gate.allowsAutomaticSnapshots)
        let automatic = AutomaticSnapshots(supervisor: world.supervisor, library: world.library, gate: world.gate)
        let before = try await world.supervisor.snapshotRecords(of: "dev").count
        await automatic.check(now: .now.addingTimeInterval(7 * 24 * 3600))
        #expect(try await world.supervisor.snapshotRecords(of: "dev").count == before)
    }

    @Test func readyOnlyWhenNoLockIsHeld() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)"), at: world.library.machineLock(of: machine.id))
        world.update()

        _ = try await host.drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)
        #expect(await host.plan().phase == .draining)

        world.bundleLock.setHolder(Int32?.none, at: world.library.machineLock(of: machine.id))
        #expect(await host.plan().phase == .ready)
    }

    @Test func readyWaitsForAnEndedJobToBeReadOrTenSeconds() async throws {
        let host = world.host(timing: HostUpdate.Timing(resultGrace: .seconds(10), poll: .milliseconds(10)))
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        world.suspends(machine, through: control)
        world.update()
        _ = await host.identity()
        let job = try await world.jobs.startJob(
            .snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)
        try await eventually(timeout: .seconds(20)) { await world.jobs.runningJobs().isEmpty }

        _ = try await host.drain(
            [machine.id.description: .suspend], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.b.signature)
        try await eventually(timeout: .seconds(20)) { control.suspendCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await host.plan().phase == .draining, "nobody read the job's result")

        _ = try await world.jobs.job(job.id, waiting: .zero)
        #expect(await host.plan().phase == .ready)
    }

    @Test func anIdleOutdatedDaemonAnswersRestarting() async throws {
        let host = world.host()
        _ = try await world.createMachine()
        world.update()

        let identity = await host.noteOtherBuild(FakeInstalledApp.b.signature)

        #expect(identity.phase == .restarting && identity.build == FakeInstalledApp.a)
        #expect(world.opened == 0)
    }

    // Each request of the app keeps a ready osmatesd for `readyExit` more. A request counts once it has returned
    // before the exit, so that a test the host stalls checks only what osmatesd had taken.
    @Test func aReadyDaemonExitsAfterTheApp() async throws {
        let readyExit = Duration.seconds(1)
        let host = world.host(timing: HostUpdate.Timing(readyExit: readyExit, poll: .milliseconds(10)))
        world.update()
        var requests: [(sent: ContinuousClock.Instant, returned: ContinuousClock.Instant)] = []

        let drained = ContinuousClock.now
        _ = try await host.drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)
        // The drain is the first request, taken before any exit.
        requests.append((drained, drained))
        #expect(await host.plan().phase == .ready)
        let keptUntil = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < keptUntil, world.exits == 0 {
            let sent = ContinuousClock.now
            await host.noteAppRequest()
            requests.append((sent, .now))
            try await Task.sleep(for: .milliseconds(100))
        }

        try await eventually(timeout: .seconds(20)) { world.exits == 1 }
        let exited = try #require(world.exitedAt)
        let last = try #require(requests.filter { $0.returned < exited }.last)
        #expect(exited - last.sent >= readyExit, "it exited \(exited - last.sent) after the app's last request")
    }

    @Test func opensTheAppOnceWhenANewerClientIsRefused() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        world.update()

        let first = await host.noteOtherBuild(FakeInstalledApp.b.signature)
        let second = await host.noteOtherBuild(FakeInstalledApp.b.signature)

        #expect(first.phase == .outdated && second.phase == .outdated)
        try await eventually(timeout: .seconds(20)) { world.opened == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(world.opened == 1)
    }

    @Test func drainIsRefusedFromAnEarlierBuildAndForAnotherPath() async throws {
        let host = world.host()
        world.update()

        await #expect(throws: ServiceError.self) {
            try await host.drain(
                [:], application: world.app.launchPath.path(percentEncoded: false),
                caller: FakeInstalledApp.a.signature)
        }
        await #expect(throws: ServiceError.self) {
            try await host.drain([:], application: "/Users/me/Downloads/OSMates.app", caller: "bbbb2222")
        }
        #expect(!world.gate.isDraining)
    }

    @Test func aReplacedDaemonAnswersRestartingFromItsStart() async throws {
        let replaced = UpdateWorld(own: .replaced)
        let host = replaced.host()

        let identity = await host.noteOtherBuild(FakeInstalledApp.b.signature)

        #expect(identity.phase == .restarting && identity.build.signature == AppBuild.replacedSignature)
        await #expect(throws: ServiceError.self) {
            _ = try await replaced.supervisor.start(Fixtures.spec())
        }
    }

    @Test func anOutdatedDaemonResumesNoCreation() async throws {
        let host = world.host()
        await world.images.setFailure(FakeStoreError.unreadable)
        _ = try? await world.supervisor.createMachine(
            MachineRequest(name: "deb", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        await world.images.setFailure(nil)
        world.update()
        _ = await host.identity()

        await #expect(throws: ServiceError.self) { _ = try await world.supervisor.resumeCreation(named: "deb") }
        #expect(await world.images.requests.count == 1, "no download began again")
    }

    // A download that ends after the swap meets the gate at its seed, and the next osmatesd goes on with it.
    @Test func aCreationThatReachesItsSeedAfterTheSwapStaysResumable() async throws {
        let host = world.host()
        await world.images.holdRequests()
        let creation = Task {
            try await world.supervisor.createMachine(
                MachineRequest(name: "deb", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        }
        try await eventually(timeout: .seconds(20)) { await world.images.requests.count == 1 }
        world.update()
        _ = await host.identity()

        await world.images.release()

        guard case .failure(ServiceError.updatePending) = await creation.result else {
            Issue.record("the seed was written by an outdated osmatesd")
            return
        }
        let record = try #require(await world.store.records.values.first { $0.name == "deb" })
        #expect(record.failure == nil)
        let next = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: world.library,
            hostNetwork: FakeHostNetwork(), processes: world.processes, processIdentifier: 101, version: "0.2.99")
        #expect(await next.resumableCreations() == ["deb"])
    }

    // ADR-0093 point 7: a job's result waits 10 seconds for its client, also when the job ended before the swap.
    @Test func aJobThatEndedJustBeforeTheSwapHoldsTheRestart() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        _ = try await world.run(machine)
        let job = try await world.jobs.startJob(
            .snapshot(machine: "dev", name: nil, includingMemory: false), media: nil)
        try await eventually(timeout: .seconds(20)) { await world.jobs.runningJobs().isEmpty }
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        world.update()

        #expect(await host.noteOtherBuild(FakeInstalledApp.b.signature).phase == .outdated)
        _ = try await world.jobs.job(job.id, waiting: .zero)
        #expect(await host.noteOtherBuild(FakeInstalledApp.b.signature).phase == .restarting)
    }

    @Test func aMarkThatCannotBeWrittenFailsTheStepBeforeItBegins() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        world.suspends(machine, through: control)
        await world.store.failAfterUpdates(FakeStoreError.unreadable)
        world.update()

        _ = try await host.drain(
            [machine.id.description: .suspend], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.b.signature)
        try await eventually(timeout: .seconds(20)) { await host.plan().item(machine.id.description)?.step == .failed }

        #expect(control.suspendCount == 0)
        #expect(try #require(await host.plan().item(machine.id.description)).holds)
        #expect(await world.store.afterUpdates.isEmpty)
    }

    @Test func refusesAChoiceTheItemDoesNotOffer() async throws {
        let host = world.host()
        let machine = try await world.createMachine()
        let control = try await world.run(machine)
        control.suspendRefusalAnswer = .memoryRefused(.noControllerSeen)
        world.update()
        let application = world.app.launchPath.path(percentEncoded: false)

        await #expect(throws: ServiceError.self) {
            try await host.drain([machine.id.description: .suspend], application: application, caller: "bbbb2222")
        }
        await #expect(throws: ServiceError.self) {
            try await host.drain([machine.id.description: .cancel], application: application, caller: "bbbb2222")
        }
        #expect(!world.gate.isDraining && control.suspendCount == 0)
    }

    // ADR-0093 point 10: a drain during the start's bring back leaves the machines it brings back in place.
    @Test func aDrainDuringTheBringBackKeepsItsMachines() async throws {
        let host = world.host(timing: HostUpdate.Timing(poll: .milliseconds(10), startWait: .seconds(20)))
        let alpha = try await world.createMachine("alpha")
        let beta = try await world.createMachine("beta")
        for machine in [alpha, beta] {
            try await world.store.setAfterUpdate(
                AfterUpdate(action: .start, version: "0.1.0", signature: "cccc3333", opensWindow: false),
                of: machine.id)
        }
        let zeta = try await world.createMachine("zeta")
        await world.supervisor.announce(Self.foreign(zeta), control: FakeForeignControl())
        let bringingBack = Task { await host.bringBack() }
        try await eventually(timeout: .seconds(20)) { world.launcher.launched == [alpha.id] }

        _ = try await host.drain(
            [zeta.id.description: .wait], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.a.signature)

        #expect(await host.bringBackStatus().map(\.name) == ["alpha", "beta"])
        for (index, machine) in [alpha, beta].enumerated() {
            try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == index + 1 }
            _ = try await world.supervisor.checkIn(machine.id, worker: Int32(7 + index), control: FakeMachineControl())
            try await world.supervisor.report(.running, detail: nil, for: machine.id)
        }
        await bringingBack.value
        #expect(world.launcher.launched == [alpha.id, beta.id])
        #expect(await world.store.afterUpdates.isEmpty)
    }

    // A machine a drain of another build ended and this osmatesd brought back is a new item in a later drain.
    @Test func aLaterDrainTakesAMachineAnEarlierOneEnded() async throws {
        let host = world.host(timing: HostUpdate.Timing(poll: .milliseconds(10), startWait: .seconds(20)))
        let machine = try await world.createMachine()
        let supervisor = world.supervisor
        let foreign = Self.foreign(machine)
        await supervisor.announce(
            foreign,
            control: FakeForeignControl { _ in
                var ended = foreign
                ended.state = .suspended
                Task { await supervisor.announce(ended, control: FakeForeignControl()) }
            })
        let control = FakeMachineControl()
        control.onStop = {}

        _ = try await host.drain(
            [machine.id.description: .suspend], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.a.signature)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched == [machine.id] }
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) { await host.bringBackStatus().map(\.step) == [.started] }
        world.update()

        let item = try #require(await host.plan().item(machine.id.description))
        #expect(item.kind == .machine && item.holds && item.step == .holds)
        _ = try await host.drain(
            [machine.id.description: .shutDown], application: world.app.launchPath.path(percentEncoded: false),
            caller: FakeInstalledApp.b.signature)
        try await eventually(timeout: .seconds(20)) { control.stopCount == 1 }
    }

    @Test func stopsDownloadsWithoutHoldingAndTheNextDaemonGoesOn() async throws {
        let host = world.host()
        await world.images.holdRequests()
        let creation = Task {
            try await world.supervisor.createMachine(
                MachineRequest(name: "deb", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        }
        try await eventually(timeout: .seconds(20)) { await world.images.requests.count == 1 }
        world.update()
        let item = try #require(await host.plan().items.first { $0.name == "deb" })
        #expect(item.kind == .creation && !item.holds && item.step == .paused)

        _ = try await host.drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)
        _ = await creation.result

        let record = try #require(await world.store.records.values.first { $0.name == "deb" })
        #expect(record.failure == nil, "a download the update stopped is no failure")
        let next = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: world.library,
            hostNetwork: FakeHostNetwork(), processes: world.processes, processIdentifier: 101, version: "0.2.99")
        #expect(await next.resumableCreations() == ["deb"])
    }
}

// osmatesd's end of a worker of another build, as a test records it.
final class FakeForeignControl: ForeignControl {
    private let ends = Mutex<[QuitWay]>([])
    private let refusal = Mutex<ServiceError?>(nil)
    private let onEnd: (@Sendable (QuitWay) -> Void)?

    init(onEnd: (@Sendable (QuitWay) -> Void)? = nil) {
        self.onEnd = onEnd
    }

    var received: [QuitWay] { ends.withLock { $0 } }

    func refuse(with error: ServiceError) {
        refusal.withLock { $0 = error }
    }

    func end(_ way: QuitWay) async throws {
        if let error = refusal.withLock({ $0 }) { throw error }
        ends.withLock { $0.append(way) }
        onEnd?(way)
    }
}
