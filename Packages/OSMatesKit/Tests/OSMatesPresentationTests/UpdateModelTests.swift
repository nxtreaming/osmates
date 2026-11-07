import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// ADR-0093 points 8 and 17: the sheet asks once per launch, Later leaves the library's view of the update, and a
// replaced app offers Relaunch.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UpdateModelTests {
    static let machine = UpdatePlan.Item(
        id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
        engineRevision: "e1", memory: 4 << 30, state: "running")
    static let job = UpdatePlan.Item(
        id: "job-0123456789ab", name: "vm exec debian", kind: .job, state: "running on debian")

    let app = FakeInstalledApp(own: .build(FakeInstalledApp.b))
    let agent = FakeLaunchAgentControl(registeredBuild: FakeInstalledApp.a.signature)
    let service = FakeUpdateService(
        identity: ServiceIdentity(
            build: FakeInstalledApp.a, application: "/Applications/OSMates.app", processIdentifier: 512,
            phase: .outdated),
        plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine, Self.job]))
    let relaunched = Locked(0)

    func model(announce: @escaping @MainActor (UpdateModel.Problem) -> Void = { _ in }) -> UpdateModel {
        let transition = UpdateTransition(
            service: service, app: app, agent: agent, loginJob: FakeLaunchAgentControl(),
            remoteHelper: FakeLaunchAgentControl(), lock: FakeBundleLock(),
            lockFile: URL(filePath: "/tmp/finish-update.lock"), processIdentifier: 300, isIdle: { true },
            timing: UpdateTransition.Timing(
                poll: .milliseconds(10), registerRetry: (.milliseconds(10), .milliseconds(100)),
                identityWait: .seconds(2), bringBackWait: .seconds(2)))
        return UpdateModel(
            transition: transition, installedVersion: "0.2.99",
            relaunch: { [relaunched] in relaunched.withLock { $0 += 1 } },
            announce: announce)
    }

    @Test func showsTheSheetOncePerLaunch() async {
        let model = model()

        await model.check()
        #expect(model.isSheetShown && model.runningVersion == "0.2.0" && model.installedVersion == "0.2.99")
        model.later()
        await model.check()

        #expect(!model.isSheetShown, "once per launch")
        #expect(model.showsPending)
    }

    @Test func laterKeepsThePendingView() async {
        let model = model()
        await model.check()

        model.later()

        #expect(!model.isSheetShown && model.showsPending && model.canFinish)
        model.change()
        #expect(model.isSheetShown)
    }

    // A notification's or the menu's link with nothing to finish opens no empty sheet; the first pending check does.
    @Test func aLinkWithNothingToFinishOpensNothing() async {
        let model = model()

        model.change()
        #expect(!model.isSheetShown)

        await model.check()
        #expect(model.isSheetShown && model.canFinish)
    }

    @Test func rowsOfferTheirChoicesWithReasons() async {
        var refused = Self.machine
        refused.refusal = "it is still starting"
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [refused, Self.job]))
        let model = model()

        await model.check()

        let machine = model.rows.first { $0.id == refused.id }
        #expect(machine?.choices == [.shutDown, .wait] && machine?.choice == .wait)
        #expect(machine?.why == "It cannot be suspended: it is still starting.")
        let job = model.rows.first { $0.id == Self.job.id }
        #expect(job?.choices == [.wait, .cancel] && job?.choice == .wait)
        model.choose(.cancel, for: Self.job.id)
        model.choose(.suspend, for: refused.id)
        #expect(model.rows.first { $0.id == Self.job.id }?.choice == .cancel)
        #expect(model.rows.first { $0.id == refused.id }?.choice == .wait, "Suspend is not offered")
    }

    @Test func finishIsOffOnAReadOnlyVolume() async {
        app.isOnReadOnlyVolume = true
        let model = model()

        await model.check()

        #expect(!model.canFinish && !model.isSheetShown && model.showsPending)
    }

    @Test func rowsCarryTheirStepsWhileTheUpdateFinishes() async {
        let model = model()
        await model.check()
        service.onDrain { plan in
            var draining = plan
            draining.phase = .draining
            draining.items[0].step = .suspending
            return draining
        }
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        let finishing = Task { await model.finish() }

        let deadline = ContinuousClock.now + .seconds(5)
        while model.rows.first?.step != .suspending, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.rows.first?.step == .suspending && model.isFinishing)
        var failing = Self.machine
        failing.step = .failed
        failing.reason = "its save failed"
        service.set(plan: UpdatePlan(phase: .draining, room: 100 << 30, items: [failing]))
        await finishing.value

        #expect(model.failure == "debian: its save failed" && !model.isFinishing && model.canFinish)
        #expect(model.rows.first?.choices.isEmpty == false, "the person chooses again")
    }

    @Test func aReplacedAppOffersRelaunch() async {
        app.replace(with: AppBuild(version: "0.3.0", signature: "dddd4444"))
        let model = model()

        await model.check()
        model.relaunch()

        #expect(model.situation == .replaced && model.showsPending && !model.canFinish)
        #expect(relaunched.withLock { $0 } == 1)
    }

    @Test func announcesAMachineThatCameBackFromItsDisk() async {
        let announced = Mutex<[UpdateModel.Problem]>([])
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        service.onDrain { plan in
            var ready = plan
            ready.phase = .ready
            ready.items = []
            return ready
        }
        let service = service
        agent.onRegister {
            service.set(
                identity: ServiceIdentity(
                    build: FakeInstalledApp.b, application: "/Applications/OSMates.app", processIdentifier: 600,
                    phase: .serving))
            service.set(bringBack: [
                BringBack(name: "debian", step: .started, detail: "Its memory does not load.", fromDisk: true),
                BringBack(name: "alpine", step: .started, detail: "Resumed from memory saved earlier."),
            ])
        }
        let model = model { problem in announced.withLock { $0.append(problem) } }
        await model.check()
        await model.finish()

        #expect(announced.withLock { $0 }.map(\.machine) == ["debian"])
        #expect(model.situation == .current && !model.showsPending)
    }

    @Test func aMachineThatDidNotComeBackIsAnnouncedAndTheUpdateIsFinished() async {
        let announced = Mutex<[UpdateModel.Problem]>([])
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        service.onDrain { plan in
            var ready = plan
            ready.phase = .ready
            ready.items = []
            return ready
        }
        let service = service
        agent.onRegister {
            service.set(
                identity: ServiceIdentity(
                    build: FakeInstalledApp.b, application: "/Applications/OSMates.app", processIdentifier: 600,
                    phase: .serving))
            service.set(bringBack: [BringBack(name: "debian", step: .failed, detail: "Its disk is missing.")])
        }
        let model = model { problem in announced.withLock { $0.append(problem) } }
        await model.check()
        await model.finish()

        #expect(announced.withLock { $0 }.map(\.detail) == ["Its disk is missing."])
        #expect(model.situation.isFinished && !model.showsPending && model.failure == nil)
    }

    // B-D19: a machine that does not come back is told of once in each update, also in a later update of this launch.
    @Test func eachUpdateAnnouncesItsOwnProblems() async {
        let announced = Mutex<[UpdateModel.Problem]>([])
        service.onDrain { plan in
            var ready = plan
            ready.phase = .ready
            ready.items = []
            return ready
        }
        let service = service
        agent.onRegister {
            service.set(
                identity: ServiceIdentity(
                    build: FakeInstalledApp.b, application: "/Applications/OSMates.app", processIdentifier: 600,
                    phase: .serving))
            service.set(bringBack: [BringBack(name: "debian", step: .failed, detail: "Its disk is missing.")])
        }
        let model = model { problem in announced.withLock { $0.append(problem) } }
        for _ in 0..<2 {
            service.set(
                identity: ServiceIdentity(
                    build: FakeInstalledApp.a, application: "/Applications/OSMates.app", processIdentifier: 512,
                    phase: .outdated))
            service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
            await model.check()
            await model.finish()
        }

        #expect(announced.withLock { $0 }.map(\.machine) == ["debian", "debian"])
    }

    // ADR-0111: a notification's click opens the update's sheet through the app's scheme, and only that link does.
    @Test func takesOnlyTheUpdatesLink() throws {
        #expect(UpdateModel.link.absoluteString == "osmates://update")
        #expect(UpdateModel.isLink(try #require(URL(string: "osmates://update"))))
        #expect(UpdateModel.isLink(try #require(URL(string: "OSMates://update"))))
        let others = [
            "osmates://update/", "osmates://update?finish=1", "osmates://update#x", "osmates://ana@update",
            "osmates://update:80", "osmates://Update", "other://update", "osmates://approval/apr-0123456789ab",
            "osmates://machine/\(VirtualMachineID())/snapshots",
        ]
        for text in others {
            #expect(!UpdateModel.isLink(try #require(URL(string: text))), "\(text)")
        }
    }
}
