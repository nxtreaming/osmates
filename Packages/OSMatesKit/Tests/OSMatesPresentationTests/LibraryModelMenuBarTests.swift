import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0111: the menu bar extra's actions go through the library's model and osmatesd's existing requests, and a window
// the person asks for comes forward only while OSMates is active.
extension LibraryModelTests {
    static let desk = DisplaySpec(width: 1280, height: 800)

    func menu(_ model: LibraryModel) -> MenuBarContent {
        MenuBarContent(
            items: model.items, isLoaded: model.isLoaded, isUnreachable: model.connectionProblem != nil,
            isUpdating: model.otherBuild != nil)
    }

    // An engine machine whose microphone is on, as the Sound pane leaves it (ADR-0099).
    func microphoneOn(_ name: String) async throws -> MachineConfiguration {
        var machine = try await machine(name)
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.memorySize = 4 << 30
        machine.display = Self.desk
        machine.sound = SoundSettings(muted: false, microphone: true)
        try await store.update(machine)
        return machine
    }

    @Test func pausesAndResumesThroughOsmatesd() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)

        #expect(await MenuBarContent.perform(.pause, on: try #require(item(model, "desk")), in: model) == nil)
        #expect(control.pauseCalls == ["pause"])
        try await supervisor.report(.paused, detail: nil, pauseReason: .person, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canResumeMachine == true }
        #expect(menu(model).running.first?.actions.contains(.resume) == true)

        #expect(await MenuBarContent.perform(.resume, on: try #require(item(model, "desk")), in: model) == nil)
        #expect(control.pauseCalls == ["pause", "resume"])
        try await supervisor.report(.running, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canPause == true }
        running.cancel()
    }

    @Test func suspendsAndAStartResumes() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        try await supervisor.record(.suspendable(true), for: desk.id)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canSuspend == true }

        let suspension = Suspension(
            savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct, discController: true)
        let suspend = Task { await model.suspend(try #require(item(model, "desk"))) }
        try await eventually(timeout: .seconds(3)) { control.suspendCount == 1 }
        await store.suspend(desk.id, suspension)
        try await supervisor.report(WorkerReport(.suspended, worker: 7, suspension: suspension), for: desk.id)
        launcher.exit(7)
        try await suspend.value
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.isSuspended == true }
        #expect(model.failure == nil)
        #expect(menu(model).startable.map(\.name) == ["desk"])

        #expect(await MenuBarContent.perform(.start, on: try #require(item(model, "desk")), in: model) == nil)
        let assignment = try await supervisor.checkIn(desk.id, worker: 8, control: control)
        #expect(assignment.spec.savedState == .suspension)
        running.cancel()
    }

    @Test func aRefusedSuspendIsAFailureWithItsExplanation() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        try await supervisor.record(.suspendable(true), for: desk.id)
        let refusal = ServiceError.cannotSuspend("desk", reason: "its guest's USB controller has no driver")
        control.onSuspend = { throw refusal }
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canSuspend == true }

        let entry = try #require(item(model, "desk"))
        let failure = try #require(await MenuBarContent.perform(.suspend, on: entry, in: model))

        #expect(failure.action == .suspend && failure.machine == "desk")
        #expect(Explanation(failure.error) == refusal.explanation)
        running.cancel()
    }

    @Test func listsWhetherTheWorkerCanSuspend() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        #expect(item(model, "desk")?.canSuspend == false)

        try await supervisor.record(.suspendable(true), for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canSuspend == true }

        try await supervisor.report(.stopped, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .stopped }
        #expect(item(model, "desk")?.workerCanSuspend == false)
        running.cancel()
    }

    // A start from the command line shows in the menu as soon as its event comes: every poll and the event request's
    // own wait are an hour, longer than the suite's time limit.
    @Test func listsAMachineOnItsEvent() async throws {
        let dev = try await machine("dev")
        let hour = Duration.seconds(3600)
        let model = makeModel(
            timing: LibraryModel.Timing(
                eventWait: hour, creationPoll: hour, thumbnailPoll: hour, retry: hour, personWindowWait: hour))
        let running = try await run(model)

        _ = try await supervisor.startMachine(named: "dev")
        try await eventually { menu(model).running.first?.item.id == dev.id }

        #expect(menu(model).running.map(\.item.id) == [dev.id])
        running.cancel()
    }

    // One stream of events however often the app asks, and a caller's end does not end it.
    @Test func followsOnceForTheAppsLife() async throws {
        var timing = Self.modelTiming
        timing.eventWait = .seconds(30)
        let model = makeModel(timing: timing)
        let following = model.follow()
        let caller = Task { await model.follow().value }
        #expect(model.follow() == following)

        try await eventually(timeout: .seconds(3)) { model.isLoaded && service.calls("events") >= 2 }
        try await Task.sleep(for: .milliseconds(100))
        // The load's request, then one wait; a second stream would have asked twice more.
        #expect(service.calls("events") == 2)
        caller.cancel()
        _ = try await machine("dev")
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        #expect(item(model, "dev")?.state == .stopped && !following.isCancelled)
        following.cancel()
    }

    // ADR-0111 point 5: in front is OSMates active with the library shown in an active scene, which a minimized
    // library is not.
    @Test func isInFrontOnlyWithTheLibraryShownInTheActiveApp() {
        let model = makeModel()
        model.isActive = true
        #expect(!model.isInFront, "another app is active")
        activation.isActive = true
        #expect(model.isInFront)
        model.isActive = false
        #expect(!model.isInFront, "minimized")
        model.isActive = true
        model.isShown = false
        #expect(!model.isInFront, "closed")
    }

    @Test func keepsTheMicrophoneFromEvents() async throws {
        let win = try await machine("win", display: Self.desk)
        try await runMachine(win)
        let model = makeModel()
        let running = try await run(model)

        try await supervisor.record(.microphone(.live), for: win.id)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.microphone == .live }
        #expect(menu(model).running.first?.usesMicrophone == true)
        try await supervisor.record(.microphone(.heldForAgent), for: win.id)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.microphone == .heldForAgent }
        #expect(menu(model).running.first?.usesMicrophone == false)

        try await supervisor.report(.stopped, detail: nil, for: win.id)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.state == .stopped }
        #expect(item(model, "win")?.microphone == nil)
        running.cancel()
    }

    // osmatesd keeps the last 2,000 events across machines, so a load asks once for a machine whose microphone is on.
    @Test func asksInfoOnceForAMicrophoneOnAtLoad() async throws {
        let win = try await microphoneOn("win")
        let other = try await machine("other", display: Self.desk)
        control.reportedSoundStatus = SoundStatus(
            settings: SoundSettings(muted: false, microphone: true), microphone: .live)
        try await runMachine(win)
        try await runMachine(other, worker: 8)
        let model = makeModel()
        let running = try await run(model)

        try await eventually(timeout: .seconds(3)) { item(model, "win")?.microphone == .live }
        try await supervisor.record(.snapshotsChanged, for: other.id)
        try await Task.sleep(for: .milliseconds(300))

        #expect(service.calls("info") == 1)
        #expect(item(model, "other")?.microphone == nil)
        running.cancel()
    }

    // A macOS run may still record with the setting off, so a load asks a running macOS machine whatever it says
    // (ADR-0144).
    @Test func asksTheMicrophoneOfARunningMacOSMachineWithItOff() async throws {
        var mac = try await machine("mac", display: Self.desk)
        mac.operatingSystem = .macOS
        mac.clipboard = .off
        mac.memorySize = 4 << 30
        mac.display = DisplaySpec(width: 1920, height: 1200, scale: 2)
        mac.sound = .standard
        try await store.update(mac)
        control.reportedSoundStatus = SoundStatus(
            settings: .standard, thisRun: FrameworkSound(plays: true, records: true), microphone: .untilStop)
        try await runMachine(mac)
        let model = makeModel()
        let running = try await run(model)

        try await eventually(timeout: .seconds(3)) { item(model, "mac")?.microphone == .untilStop }

        #expect(service.calls("info") == 1)
        #expect(menu(model).running.first?.usesMicrophone == true)
        running.cancel()
    }

    @Test func bringsAWindowForwardOnlyWhileTheAppIsActive() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)

        await model.showWindow(of: try #require(item(model, "desk")))
        #expect(service.calls("showWindow") == 0 && activation.broughtForward.isEmpty)

        activation.isActive = true
        await model.showWindow(of: try #require(item(model, "desk")))
        #expect(service.calls("showWindow") == 1)
        #expect(activation.broughtForward == [LibraryModel.WindowRequest(machine: desk.id, worker: 7)])
        running.cancel()
    }

    // osmatesd's answer can wait seconds for the worker, in which the person may go to another app (ADR-0074).
    @Test func staysBackWhenTheAppLostTheFocusDuringTheRequest() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        service.holdWindowShows()

        let show = Task { await model.showWindow(of: try #require(item(model, "desk"))) }
        try await eventually(timeout: .seconds(3)) { service.heldWindowShows == 1 }
        activation.isActive = false
        service.releaseWindowShows()
        try await show.value

        #expect(control.windowShows == 1)
        #expect(activation.broughtForward.isEmpty)
        running.cancel()
    }

    @Test func aDeclinedActivationWaitsForThePersonsClick() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        var timing = Self.modelTiming
        timing.personWindowWait = .milliseconds(300)
        let model = makeModel(timing: timing)
        let running = try await run(model)
        let item = try #require(item(model, "desk"))

        await model.showWindowForThePerson(of: item)
        #expect(activation.attentionAsked == 1)
        #expect(service.calls("showWindow") == 0 && activation.broughtForward.isEmpty)
        activation.isActive = true
        await model.appBecameActive()
        #expect(service.calls("showWindow") == 1 && activation.broughtForward.count == 1)
        await model.appBecameActive()
        #expect(service.calls("showWindow") == 1, "taken once")

        activation.isActive = false
        await model.showWindowForThePerson(of: item)
        #expect(activation.attentionAsked == 2)
        try await Task.sleep(for: .milliseconds(400))
        activation.isActive = true
        await model.appBecameActive()
        #expect(service.calls("showWindow") == 1 && activation.broughtForward.count == 1, "after the wait")
        running.cancel()
    }

    @Test func aDeclinedShowWindowFromTheMenuWaitsForTheClick() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)

        #expect(await MenuBarContent.perform(.showWindow, on: try #require(item(model, "desk")), in: model) == nil)
        #expect(activation.attentionAsked == 1 && service.calls("showWindow") == 0)
        activation.isActive = true
        await model.appBecameActive()
        #expect(activation.broughtForward.map(\.machine) == [desk.id])
        running.cancel()
    }

    // Take Control pauses the agent at once; its window waits for the person's click (ADR-0085).
    @Test func aDeclinedTakeControlPausesTheAgentAndWaitsForTheClick() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        _ = try await lease(on: desk)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canTakeControl == true }

        #expect(await MenuBarContent.perform(.takeControl, on: try #require(item(model, "desk")), in: model) == nil)
        #expect(try await supervisor.info(of: "desk").control?.isPaused == true)
        #expect(activation.attentionAsked == 1)
        #expect(service.calls("showWindow") == 0 && activation.broughtForward.isEmpty)
        activation.isActive = true
        await model.appBecameActive()
        #expect(service.calls("showWindow") == 1 && activation.broughtForward.map(\.machine) == [desk.id])
        running.cancel()
    }

    @Test func aDeclinedActivationKeepsTheNewestRequest() async throws {
        let desk = try await machine("desk", display: Self.desk)
        let lab = try await machine("lab", display: Self.desk)
        try await runMachine(desk, worker: 7)
        try await runMachine(lab, worker: 8)
        let model = makeModel()
        let running = try await run(model)

        await model.showWindowForThePerson(of: try #require(item(model, "desk")))
        await model.showWindowForThePerson(of: try #require(item(model, "lab")))
        activation.isActive = true
        await model.appBecameActive()

        #expect(activation.attentionAsked == 2)
        #expect(activation.broughtForward == [LibraryModel.WindowRequest(machine: lab.id, worker: 8)])
        running.cancel()
    }

    // ADR-0104: the library opens on the machine with the alert of a failure the action left.
    @Test func aNewFailureSelectsTheMachine() async throws {
        let mac1 = try await macOS("mac1")
        let mac2 = try await macOS("mac2")
        _ = try await macOS("mac3")
        try await runMachine(mac1, worker: 7)
        try await runMachine(mac2, worker: 8)
        let model = makeModel()
        let running = try await run(model)
        let mac3 = try #require(menu(model).startable.first { $0.name == "mac3" })

        model.selection = mac1.id
        let failure = try #require(await MenuBarContent.perform(.start, on: mac3, in: model))

        #expect(failure.action == .start && failure.machine == "mac3")
        #expect(failure.id == model.failure?.id)
        #expect(model.selection == mac3.id)
        running.cancel()
    }

    @Test func aStaleFailureIsNotTheActions() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        model.report(.compact, machine: "other", error: ServiceError.noSuchMachine("other"))
        let stale = try #require(model.failure)

        model.selection = nil
        #expect(await MenuBarContent.perform(.pause, on: try #require(item(model, "desk")), in: model) == nil)
        #expect(model.failure?.id == stale.id && model.selection == nil)
        running.cancel()
    }

    // End Agent Session must also be available from the menu bar (ADR-0155 point 6).
    @Test func endsTheAgentsSession() async throws {
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        _ = try await lease(on: desk)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) {
            menu(model).running.first?.actions.contains(.endAgentSession) == true
        }

        #expect(await MenuBarContent.perform(.endAgentSession, on: try #require(item(model, "desk")), in: model) == nil)

        #expect(try await supervisor.info(of: "desk").control == nil)
        try await eventually(timeout: .seconds(3)) {
            menu(model).running.first?.actions.contains(.endAgentSession) == false
        }
        running.cancel()
    }

    // A failure selects its machine, so a search that hides it goes and the library's alert names what shows.
    @Test func aFailureOnAMachineTheSearchHidesClearsTheSearch() async throws {
        _ = try await macOS("mac1")
        _ = try await macOS("mac2")
        _ = try await macOS("mac3")
        try await runMachine(try await macOS("mac4"), worker: 7)
        try await runMachine(try await macOS("mac5"), worker: 8)
        let model = makeModel()
        let running = try await run(model)
        model.searchText = "mac1"
        let mac3 = try #require(menu(model).startable.first { $0.name == "mac3" })
        #expect(!model.visibleItems.contains { $0.id == mac3.id })

        let failure = try #require(await MenuBarContent.perform(.start, on: mac3, in: model))

        #expect(failure.machine == "mac3" && model.selection == mac3.id)
        #expect(model.searchText.isEmpty && model.visibleItems.contains { $0.id == mac3.id })
        running.cancel()
    }

    // A Show Window osmatesd refused comes back to the extra, which opens the library on its alert.
    @Test func aRefusedShowWindowFromTheMenuIsItsFailure() async throws {
        _ = try await machine("lab")
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        model.searchText = "lab"
        model.selection = try #require(item(model, "lab")).id
        activation.isActive = true
        service.refusesWindowShows = true

        let shown = try #require(item(model, "desk"))
        let failure = try #require(await MenuBarContent.perform(.showWindow, on: shown, in: model))

        #expect(failure.action == .showWindow && failure.machine == "desk")
        #expect(failure.id == model.failure?.id)
        #expect(model.selection == desk.id)
        #expect(model.searchText.isEmpty && model.visibleItems.contains { $0.id == desk.id })
        #expect(activation.broughtForward.isEmpty)
        running.cancel()
    }

    // The extra had returned before the person's click; the failure still selects its machine for the library.
    @Test func aRefusedShowWindowAfterTheClickSelectsItsMachine() async throws {
        _ = try await machine("lab")
        let desk = try await machine("desk", display: Self.desk)
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        model.searchText = "lab"

        #expect(await MenuBarContent.perform(.showWindow, on: try #require(item(model, "desk")), in: model) == nil)
        service.refusesWindowShows = true
        activation.isActive = true
        await model.appBecameActive()

        let failure = try #require(model.failure)
        #expect(failure.action == .showWindow && failure.machine == "desk")
        #expect(model.selection == desk.id && model.searchText.isEmpty)
        #expect(activation.broughtForward.isEmpty)
        running.cancel()
    }

    @Test func refreshesTheSelectedInfoOnlyWhileShown() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        model.isShown = false
        let running = try await run(model)
        model.selection = dev.id

        try await supervisor.record(.agentConnected(agent: "0.2.0 (c4a0547e)"), for: dev.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(service.calls("info") == 0 && model.selectedInfo == nil)

        model.isShown = true
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.status.id == dev.id }
        #expect(service.calls("info") == 1)
        running.cancel()
    }
}
