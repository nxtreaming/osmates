import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0111: the menu bar extra lists what a worker runs or is on its way to run, with the window's and the library's
// rules for each action, and the library's machines that can start.
@Suite struct MenuBarContentTests {
    static let display = DisplaySpec(width: 1280, height: 800)
    static let room = PauseReason.volumeLow(path: "/m/disk.img", resumesAt: 6 << 30)
    static let full = PauseReason.volumeFull(path: "/m/disk.img")
    static let tpm = PauseReason.tpmStateUnsaved(path: "/m/tpm", reason: "Permission denied")

    struct Machine {
        var name: String
        var state: VirtualMachineState
        var inLibrary = true
        var hasDisplay = true
        var worker: Int32? = 7
        var pause: PauseReason?
        var canSuspend = false
        var temporary = false
        var wait: StartWait?
        var control: ControlSummary?
        var compaction: JobID?

        func listed() -> ListedMachine {
            let id = VirtualMachineID()
            let display = hasDisplay ? MenuBarContentTests.display : nil
            let status = VirtualMachineStatus(
                id: id, name: name, state: state, workerProcessIdentifier: state.isFinal ? nil : worker,
                detail: pause?.description, pauseReason: pause, display: display, control: control, startWait: wait,
                canSuspend: canSuspend)
            let configuration =
                inLibrary
                ? MachineConfiguration(
                    id: id, name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                    display: display, account: GuestAccount(user: "ana"), isEphemeral: temporary)
                : nil
            return ListedMachine(status: status, configuration: configuration, compaction: compaction)
        }
    }

    func items(_ machines: [Machine], creations: [String] = []) -> [LibraryEntry] {
        let creations = creations.map { name in
            CreationStatus(
                creation: MachineCreation(
                    request: MachineRequest(
                        name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)),
                state: .inProgress(step: .preparing, job: JobID()))
        }
        return LibraryEntry.items(
            from: LibraryListing(machines: machines.map { $0.listed() }, creations: creations), templates: [])
    }

    func content(_ machines: [Machine], creations: [String] = []) -> MenuBarContent {
        MenuBarContent(
            items: items(machines, creations: creations), isLoaded: true, isUnreachable: false, isUpdating: false)
    }

    func row(_ machine: Machine) throws -> MenuBarContent.Row {
        try #require(content([machine]).running.first)
    }

    @Test func aViewedMachinesRowNamesItsViewers() throws {
        let entries = items([Machine(name: "dev", state: .running), Machine(name: "win", state: .running)])
        let dev = try #require(entries.first { $0.name == "dev" })
        let content = MenuBarContent(
            items: entries, isLoaded: true, isUnreachable: false, isUpdating: false,
            viewers: [dev.id: ["Studio", "iPhone"]])
        #expect(content.running.first { $0.item.name == "dev" }?.viewers == ["Studio", "iPhone"])
        #expect(content.running.first { $0.item.name == "win" }?.viewers == [])
    }

    @Test func listsMachinesThatRunOrAreOnTheirWay() {
        let content = content(
            [
                Machine(name: "running", state: .running), Machine(name: "paused", state: .paused, pause: .person),
                Machine(name: "starting", state: .starting),
                Machine(name: "waiting", state: .starting, wait: StartWait(running: ["a", "b"], place: 1)),
                Machine(name: "stopping", state: .stopping), Machine(name: "temp", state: .running, temporary: true),
                Machine(name: "spec", state: .running, inLibrary: false), Machine(name: "stopped", state: .stopped),
                Machine(name: "failed", state: .failed), Machine(name: "suspended", state: .suspended),
            ], creations: ["creating"])

        #expect(
            content.running.map(\.item.name) == [
                "paused", "running", "spec", "starting", "stopping", "temp", "waiting",
            ])
        #expect(content.service == .ready)
    }

    @Test func startListsLibraryMachinesThatCanStart() {
        let content = content(
            [
                Machine(name: "stopped", state: .stopped), Machine(name: "failed", state: .failed),
                Machine(name: "suspended", state: .suspended), Machine(name: "temp", state: .stopped, temporary: true),
                Machine(name: "spec", state: .stopped, inLibrary: false),
                Machine(name: "compacting", state: .stopped, compaction: JobID()),
                Machine(name: "running", state: .running),
            ], creations: ["creating"])

        #expect(content.startable.map(\.name) == ["failed", "stopped", "suspended"])
    }

    // A menu opens a machine ssh reaches in Terminal, whether or not it has a display; ssh reaches no spec-file machine.
    @Test func offersTheWindowAndATerminal() throws {
        #expect(try row(Machine(name: "desk", state: .running)).actions.prefix(2) == [.showWindow, .openTerminal])
        #expect(try row(Machine(name: "dev", state: .running, hasDisplay: false)).actions.first == .openTerminal)
        let spec = try row(Machine(name: "spec", state: .running, inLibrary: false))
        #expect(spec.actions.contains(.showWindow) && !spec.actions.contains(.openTerminal))
        let headless = try row(Machine(name: "spec", state: .running, inLibrary: false, hasDisplay: false))
        #expect(!headless.actions.contains(.showWindow) && !headless.actions.contains(.openTerminal))
        let paused = try row(Machine(name: "desk", state: .paused, pause: .person))
        #expect(!paused.actions.contains(.openTerminal), "a paused guest answers no ssh")
    }

    @Test func pausesAndResumesOnlyWhatThePersonCanLift() throws {
        let running = try row(Machine(name: "desk", state: .running))
        #expect(
            running.actions.contains(.pause) && !running.actions.contains(.resume) && running.status.phase == .running)
        let paused = try row(Machine(name: "desk", state: .paused, pause: .person))
        #expect(paused.actions.contains(.resume) && !paused.actions.contains(.pause))
        #expect(paused.status.phase == .paused(.person))
        for hold in [Self.full, Self.room, Self.tpm] {
            let held = try row(Machine(name: "desk", state: .paused, pause: hold))
            #expect(!held.actions.contains(.pause) && !held.actions.contains(.resume), "\(hold)")
            #expect(held.status.phase == .paused(hold))
        }
        let stopping = try row(Machine(name: "desk", state: .stopping))
        #expect(!stopping.actions.contains(.pause) && !stopping.actions.contains(.resume))
        #expect(stopping.status.phase == .stopping)
    }

    // Only a full wake shows the menu; snapshots and suspends stay the person's (ADR-0109).
    @Test func resumesAndShutsDownAMachineHeldWhileTheMacSleeps() throws {
        let held = try row(Machine(name: "desk", state: .paused, pause: .hostAsleep, canSuspend: true))
        #expect(held.actions == [.showWindow, .resume, .shutDown])
        #expect(held.groups == [[.showWindow], [.resume, .shutDown]])
        #expect(held.status.phase == .paused(.hostAsleep))
    }

    // The worker's answer, with the window's rule on the state (ADR-0064).
    @Test func suspendsOnlyWhereTheWorkerCan() throws {
        #expect(try row(Machine(name: "desk", state: .running, canSuspend: true)).actions.contains(.suspend))
        #expect(try !row(Machine(name: "desk", state: .running)).actions.contains(.suspend))
        let paused = Machine(name: "desk", state: .paused, pause: .person, canSuspend: true)
        #expect(try row(paused).actions.contains(.suspend))
        let unable = [
            Machine(name: "desk", state: .paused, pause: Self.room, canSuspend: true),
            Machine(name: "desk", state: .running, canSuspend: true, temporary: true),
            Machine(name: "desk", state: .running, inLibrary: false, canSuspend: true),
            Machine(name: "desk", state: .running, worker: nil, canSuspend: true),
        ]
        for machine in unable {
            #expect(try !row(machine).actions.contains(.suspend), "\(machine)")
        }
    }

    // A guest the host holds at a failed write cannot answer: its window asks before it forces the stop (ADR-0073).
    @Test func shutsDownOnlyWhereTheGuestIsAsked() throws {
        for machine in [
            Machine(name: "desk", state: .running), Machine(name: "desk", state: .paused, pause: .person),
            Machine(name: "desk", state: .paused, pause: Self.room),
        ] {
            #expect(try row(machine).actions.contains(.shutDown), "\(machine)")
        }
        for hold in [Self.full, Self.tpm] {
            let held = try row(Machine(name: "desk", state: .paused, pause: hold))
            #expect(held.actions == [.showWindow], "\(hold)")
        }
    }

    @Test func cancelsAWaitingStart() throws {
        let waiting = try row(
            Machine(name: "mac", state: .starting, wait: StartWait(running: ["mac1", "mac2"], place: 1)))
        #expect(waiting.actions == [.cancelStart])
        #expect(waiting.status.phase == .waitingToStart)
        #expect(try row(Machine(name: "mac", state: .starting)).actions.isEmpty)
    }

    @Test func agentActionsFollowTheLease() throws {
        let driving = ControlSummary(holder: "“claude-code”", name: "claude-code", isPaused: false)
        let paused = ControlSummary(holder: "“claude-code”", name: "claude-code", isPaused: true)
        let driven = try row(Machine(name: "desk", state: .running, control: driving))
        #expect(driven.actions.contains(.takeControl) && !driven.actions.contains(.resumeAgent))
        let taken = try row(Machine(name: "desk", state: .running, control: paused))
        #expect(taken.actions.contains(.resumeAgent) && !taken.actions.contains(.takeControl))
        let none = try row(Machine(name: "desk", state: .running))
        #expect(!none.actions.contains(.takeControl) && !none.actions.contains(.resumeAgent))
        #expect(driven.actions.contains(.endAgentSession) && taken.actions.contains(.endAgentSession))
        #expect(!none.actions.contains(.endAgentSession))
    }

    @Test func ordersTheActions() throws {
        let driving = ControlSummary(holder: "“claude-code”", name: "claude-code", isPaused: false)
        let row = try row(Machine(name: "desk", state: .running, canSuspend: true, control: driving))
        #expect(
            row.groups == [
                [.showWindow, .openTerminal], [.takeControl, .endAgentSession, .pause, .suspend, .shutDown],
            ])
        // The extra performs every action its placement holds.
        #expect(row.actions.map(\.machineAction) == row.item.actions.items(in: .menuBarExtra).joined().map(\.action))
    }

    // Control Center names OSMates for every worker; the extra names the machine (ADR-0099 point 10).
    @Test func showsTheMicrophoneOnlyWhileLive() throws {
        var items = items([Machine(name: "win", state: .running)])
        items[0].microphone = .live
        let live = try #require(
            MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: false).running.first)
        #expect(live.usesMicrophone && live.status.phase == .running)
        for state in [MicrophoneState.off, .idle, .asking, .denied, .heldForAgent, .unavailable, nil] {
            items[0].microphone = state
            let row = try #require(
                MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: false).running.first)
            #expect(!row.usesMicrophone, "\(String(describing: state))")
        }
    }

    // A Virtualization.framework run can record the Mac at any time while its run has the input (ADR-0144).
    @Test func connectedAndUntilStopShowTheMicrophone() throws {
        var items = items([Machine(name: "mac", state: .running)])
        for state in [MicrophoneState.connected, .untilStop] {
            items[0].microphone = state
            let row = try #require(
                MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: false).running.first)
            #expect(row.usesMicrophone, "\(state)")
        }
    }

    @Test func nextStartAndHeldDoNot() throws {
        var items = items([Machine(name: "mac", state: .running)])
        for state in [MicrophoneState.nextStart, .heldForAgent] {
            items[0].microphone = state
            let row = try #require(
                MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: false).running.first)
            #expect(!row.usesMicrophone, "\(state)")
        }
    }

    @Test func saysWhyItListsNothing() {
        let items = items([Machine(name: "desk", state: .running), Machine(name: "dev", state: .stopped)])
        let loading = MenuBarContent(items: [], isLoaded: false, isUnreachable: false, isUpdating: false)
        #expect(loading.service == .loading && loading.running.isEmpty && loading.startable.isEmpty)
        let unreachable = MenuBarContent(items: items, isLoaded: true, isUnreachable: true, isUpdating: false)
        #expect(unreachable.service == .unavailable && unreachable.running.isEmpty && unreachable.startable.isEmpty)
        let updating = MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: true)
        #expect(updating.service == .updating && updating.running.isEmpty && updating.startable.isEmpty)
        let ready = MenuBarContent(items: items, isLoaded: true, isUnreachable: false, isUpdating: false)
        #expect(ready.service == .ready && ready.running.count == 1 && ready.startable.count == 1)
    }
}

// ADR-0151 point 7: a paired Mac's questions count with this Mac's, and the item opens the one the Agent Question
// window shows first.
extension MenuBarContentTests {
    static let studio = RemoteDeviceID()

    static func question(_ sequence: UInt64) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(), sequence: sequence, client: AgentClient(key: "k", kind: .team, name: "claude-code"),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .useAgain(machine: VirtualMachineID(), name: "dev"), createdAt: .now, state: .pending)
    }

    func content(questions: [WaitingQuestion], isUnreachable: Bool = false) -> MenuBarContent {
        MenuBarContent(items: [], isLoaded: true, isUnreachable: isUnreachable, isUpdating: false, questions: questions)
    }

    @Test func noQuestionNoItem() {
        #expect(content(questions: []).questions == nil)
    }

    @Test func thisMacsQuestionComesFirstAndEveryOneCounts() throws {
        let mine = [Self.question(1), Self.question(2)]
        let theirs = Self.question(3)
        let questions = try #require(
            content(questions: mine.map { .init($0) } + [.init(theirs, mac: Self.studio, macName: "Mac mini")])
                .questions)
        #expect(questions.count == 3)
        #expect(questions.first.question.id == mine[0].id && questions.first.link == mine[0].id.url)
    }

    @Test func aPairedMacsQuestionOpensThroughThatMac() throws {
        let theirs = Self.question(3)
        let questions = try #require(
            content(questions: [.init(theirs, mac: Self.studio, macName: "Mac mini")]).questions)
        #expect(questions.count == 1 && questions.first.macName == "Mac mini")
        #expect(questions.first.link == RemoteApprovalLink(mac: Self.studio, question: theirs.id).url)
    }

    // A question waits whether or not osmatesd answers the listing.
    @Test func questionsStayWhileTheServiceIsAway() {
        let content = content(questions: [.init(Self.question(1))], isUnreachable: true)
        #expect(content.service == .unavailable && content.questions?.count == 1)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct MenuBarQuestionsTests {
    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func collectsThisMacsQuestionsThenItsPairedMacs() async throws {
        let mine = [ApprovalModelTests.question(1), ApprovalModelTests.question(2)]
        let local = ApprovalModelTests.Questions()
        local.pending.withLock { $0 = [mine] }
        let approvals = ApprovalModel(access: local)
        let following = Task { await approvals.run() }
        defer { following.cancel() }
        let channel = FakeLineChannel()
        let remoteMacs = RemoteMacsModel(
            devices: FakeRemoteDeviceService(
                devices: RemoteDevices(thisMac: nil, paired: [], reached: [RemoteMacsModelTests.studio])),
            connect: { _ in channel },
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        await remoteMacs.reload()
        let theirs = ApprovalModelTests.question(3)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([theirs])))
        try await eventually { remoteMacs.current != nil && approvals.questions.count == 2 }

        let questions = MenuBarContent.questions(of: approvals, remoteMacs)
        #expect(questions.map(\.request.id) == [mine[0].id, mine[1].id, theirs.id])
        #expect(questions.map(\.mac) == [nil, nil, RemoteMacsModelTests.studio.id])
        #expect(approvals.open(mine[1].id.url))
        #expect(MenuBarContent.questions(of: approvals, remoteMacs).first?.request.id == mine[1].id)
    }
}
