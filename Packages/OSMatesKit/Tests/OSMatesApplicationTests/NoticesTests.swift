import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What osmatesd decides to tell the person, from the supervisor's events and the library volume (ADR-0110).
@Suite(.timeLimit(.minutes(1))) struct NoticesTests {
    let source = FakeNoticeSource()
    let presenter = FakeNoticePresenter()
    let changes = Locked<[Notice]>([])
    let sequence = Locked<UInt64>(0)
    static let start = Date(timeIntervalSince1970: 10_000)
    static let gibibyte: UInt64 = 1 << 30

    static let short = Notices.Timing(hangWait: .milliseconds(100), roomCheck: .milliseconds(20))

    // The short timing on a clock only the test moves, which the hang waits sleep on.
    static func onManualClock() -> (ManualClock, Notices.Timing) {
        let clock = ManualClock()
        var timing = short
        timing.waitClock = clock
        return (clock, timing)
    }

    func makeNotices(_ timing: Notices.Timing = short) -> (Notices, Task<Void, Never>) {
        let changes = changes
        let notices = Notices(
            source: source, presenter: presenter, timing: timing, startedAt: Self.start,
            onChange: { notice in changes.withLock { $0.append(notice) } })
        return (notices, Task { await notices.run() })
    }

    func event(
        _ kind: VirtualMachineEvent.Kind, _ machine: VirtualMachineID, _ name: String, after seconds: Double = 0
    ) -> VirtualMachineEvent {
        let number = sequence.withLock {
            $0 += 1
            return $0
        }
        return VirtualMachineEvent(
            sequence: number, machine: machine, name: name, date: Self.start.addingTimeInterval(seconds), kind: kind)
    }

    func note(
        _ notices: Notices, _ kind: VirtualMachineEvent.Kind, _ machine: VirtualMachineID, _ name: String,
        after seconds: Double = 0
    ) {
        notices.note(event(kind, machine, name, after: seconds))
    }

    // Every event before it was taken once its diff shows: events are taken in order.
    func settle(_ notices: Notices) async throws {
        let marker = event(
            .workspaceDiffTaken(path: "/marker", changes: 0, returnPaths: 0, atStop: true), VirtualMachineID(),
            "marker")
        notices.note(marker)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            changes.value.contains { $0.id == .diff(marker.sequence, startedAt: Self.start) }
        }
    }

    // What changed besides the settling markers.
    var seen: [Notice] {
        changes.value.filter {
            if case .diffTaken(_, "marker", _, _, _) = $0.subject { false } else { true }
        }
    }

    func current(_ notices: Notices) async throws -> [Notice] {
        try await notices.notices(after: nil, waiting: .zero, delivering: true).notices.filter {
            if case .diffTaken(_, "marker", _, _, _) = $0.subject { false } else { true }
        }
    }

    func creation(
        _ id: VirtualMachineID, creator: String? = nil, system: GuestOperatingSystem = .windows, startedAt: Date = start
    ) -> NoticeCreation {
        NoticeCreation(id: id, startedAt: startedAt, creator: creator, system: system, file: .iso)
    }

    func listed(
        _ id: VirtualMachineID, _ name: String, creator: String? = nil, state: VirtualMachineState = .running,
        pause: PauseReason? = nil, installing: Bool = false
    ) -> NoticeMachine {
        NoticeMachine(
            id: id, name: name, state: state, pauseReason: pause, isInstalling: installing, creator: creator,
            hasDisplay: true, worker: 77)
    }

    // MARK: - Creations

    @Test func aLongCreationOfThePersonIsReady() async throws {
        let (library, terminal) = (VirtualMachineID(), VirtualMachineID())
        source.set([creation(library), creation(terminal, system: .linux)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        for (id, name) in [(library, "win11"), (terminal, "deb")] {
            note(notices, .creationStarted, id, name)
            note(notices, .created, id, name, after: 121)
        }
        try await settle(notices)

        let ready = seen.map(\.subject)
        #expect(
            ready == [
                .ready(machine: library, name: "win11", kind: .installed(.windows)),
                .ready(machine: terminal, name: "deb", kind: .downloaded),
            ])
        #expect(seen.map(\.id) == [.ready(library), .ready(terminal)])
    }

    @Test func aQuickCreationAnAgentsOrACloneIsNotReady() async throws {
        let (quick, agents, clone) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        source.set([creation(quick), creation(agents, creator: "claude")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .creationStarted, quick, "quick")
        note(notices, .created, quick, "quick", after: 119)
        note(notices, .creationStarted, agents, "agents")
        note(notices, .created, agents, "agents", after: 600)
        note(notices, .created, clone, "clone", after: 600)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    // ADR-0233: a machine osmatesd starts once made has its window in the ready notice's place; one it could not start
    // tells why however quick its creation was, and an agent's does not.
    @Test func aCreationThatStartsItsMachineTellsOnlyAStartItCouldNotMake() async throws {
        let (started, refused, agents) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        var starting = [creation(started), creation(refused), creation(agents, creator: "claude")]
        for index in starting.indices {
            starting[index].startsMachine = true
        }
        source.set(starting)
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        let why = Explanation(problem: "There isn’t enough room on Macintosh HD.")

        for (id, name) in [(started, "desk"), (refused, "web"), (agents, "agents")] {
            note(notices, .creationStarted, id, name)
            note(notices, .created, id, name, after: 600)
        }
        note(notices, .state(.starting, detail: nil), started, "desk", after: 600)
        note(notices, .notStartedWhenReady(why), refused, "web", after: 5)
        note(notices, .notStartedWhenReady(why), agents, "agents", after: 600)
        try await settle(notices)

        #expect(seen.map(\.subject) == [.notStartedWhenReady(machine: refused, name: "web", explanation: why)])
        #expect(seen.map(\.id) == [.ready(refused)])
        note(notices, .state(.starting, detail: nil), refused, "web", after: 700)
        try await settle(notices)
        #expect(try await current(notices).filter { !$0.isWithdrawn }.isEmpty, "a later start withdraws it")
    }

    // A worker that rejoined a restarted osmatesd: no creationStarted, the record's start.
    @Test func aCreationTakenBackAfterARestartCountsFromItsStartedAt() async throws {
        let id = VirtualMachineID()
        source.set([creation(id, startedAt: Self.start.addingTimeInterval(-1800))])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .state(.running, detail: nil), id, "win11")
        note(notices, .created, id, "win11", after: 10)
        try await settle(notices)

        #expect(seen.map(\.id) == [.ready(id)])
    }

    @Test func aStoppedCreationCarriesItsNondestructiveActions() async throws {
        let (failed, stopped) = (VirtualMachineID(), VirtualMachineID())
        source.set([creation(failed), creation(stopped, system: .macOS)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        let failure = Explanation(
            problem: "Windows Setup stopped.",
            actions: [.resumeCreation(name: "win11", file: .iso), .openPage(.windowsArm64Download)])
        note(notices, .creationStarted, failed, "win11")
        note(notices, .creationInterrupted(.failed(failure)), failed, "win11", after: 900)
        note(notices, .creationStarted, stopped, "mac")
        note(notices, .creationInterrupted(.installerStopped), stopped, "mac", after: 900)
        try await settle(notices)

        #expect(seen.count == 2)
        #expect(
            seen.first?.actions == [.resumeCreation(name: "win11", file: .iso), .openPage(.windowsArm64Download)])
        #expect(seen.first?.title == "Creating win11 stopped" && seen.first?.body == failure.description)
        #expect(seen.last?.actions == [.resumeCreation(name: "mac", file: nil)])
        #expect(seen.last?.body == CreationInterruption.installerStopped.description)

        var destructive = failure
        destructive.actions = [.resumeCreation(name: "win11", file: .iso), .delete(name: "win11")]
        let notice = Notice(
            id: .creation(failed), sequence: 1,
            subject: .creationStopped(machine: failed, name: "win11", explanation: destructive))
        #expect(notice.actions == [.resumeCreation(name: "win11", file: .iso)])
    }

    @Test func aQuickFailureIsNotNotified() async throws {
        let id = VirtualMachineID()
        source.set([creation(id)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .creationStarted, id, "win11")
        note(notices, .creationInterrupted(.failed(Explanation(problem: "No room."))), id, "win11", after: 30)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    // The next osmatesd goes on with it (ADR-0093 point 7).
    @Test func aCreationTheUpdateStoppedIsNotToldAsStopped() async throws {
        let id = VirtualMachineID()
        source.set([creation(id)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        let update = Explanation(
            code: ServiceError.updatePending("").caseName,
            problem: "osmatesd stopped it for OSMates' update; the next osmatesd goes on with it.", kind: .temporary)
        note(notices, .creationStarted, id, "win11")
        note(notices, .creationInterrupted(.failed(update)), id, "win11", after: 900)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    // Each start of osmatesd finds a cut creation interrupted again; only one this osmatesd ran is told.
    @Test func anInterruptionFoundAtTheStartIsNotToldAgain() async throws {
        let id = VirtualMachineID()
        source.set([creation(id, startedAt: Self.start.addingTimeInterval(-3600))])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .creationInterrupted(.installerStopped), id, "win11", after: 60)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func aStartOrDeleteWithdrawsReadyAndAResumeWithdrawsStopped() async throws {
        let (started, deleted, resumed) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        source.set([creation(started), creation(deleted), creation(resumed)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        for (id, name) in [(started, "a"), (deleted, "b")] {
            note(notices, .creationStarted, id, name)
            note(notices, .created, id, name, after: 200)
        }
        note(notices, .creationStarted, resumed, "c")
        note(notices, .creationInterrupted(.installerStopped), resumed, "c", after: 200)
        try await settle(notices)
        #expect(try await current(notices).filter { !$0.isWithdrawn }.count == 3)

        note(notices, .state(.starting, detail: nil), started, "a")
        note(notices, .deleted, deleted, "b")
        note(notices, .creationStarted, resumed, "c", after: 300)
        try await settle(notices)

        let withdrawn = try await current(notices).filter(\.isWithdrawn).map(\.id)
        #expect(Set(withdrawn) == [.ready(started), .ready(deleted), .creation(resumed)])
    }

    // MARK: - Not responding

    @Test func anUnresponsiveGuestIsDueAfterItsWait() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        let noted = ContinuousClock.now
        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.contains { $0.id == .hang(id) } }

        #expect(ContinuousClock.now - noted >= Self.short.hangWait)
        #expect(seen.first?.subject == .notResponding(machine: id, name: "dev", hasDisplay: true, worker: 77))
        #expect(seen.first?.title == "dev isn’t responding")
    }

    @Test func aDetailChangeKeepsTheWait() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        note(notices, .state(.running, detail: "Taking a snapshot."), id, "dev")
        note(notices, .state(.running, detail: "Its network is lost."), id, "dev")

        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.contains { $0.id == .hang(id) } }
    }

    @Test(arguments: [
        VirtualMachineEvent.Kind.agentConnected(agent: "0.2.0"), .restarted(inARow: nil),
        .resumedFromMemory(RestoredMemory(savedAt: start)),
    ])
    func anAnswerARestartOrAResumeFromMemoryCancelsTheWait(_ kind: VirtualMachineEvent.Kind) async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (clock, timing) = Self.onManualClock()
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually { clock.sleepers == 1 }
        note(notices, kind, id, "dev")
        try await eventually { clock.sleepers == 0 }
        clock.advance(by: Self.short.hangWait * 3)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    // The runner reports a guest still silent after a hold again, which arms a new wait.
    @Test func aPauseCancelsTheWaitAndAHangStillThereAfterItIsDueAgain() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (clock, timing) = Self.onManualClock()
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually { clock.sleepers == 1 }
        source.set([listed(id, "dev", state: .paused, pause: .person)])
        note(notices, .state(.paused, detail: "the person paused it"), id, "dev")
        try await eventually { clock.sleepers == 0 }
        clock.advance(by: Self.short.hangWait * 3)
        try await settle(notices)
        #expect(seen.isEmpty)

        source.set([listed(id, "dev")])
        note(notices, .state(.running, detail: nil), id, "dev")
        note(notices, .guestUnresponsive, id, "dev")
        try await drive(clock, by: Self.short.hangWait) { seen.contains { $0.id == .hang(id) } }
    }

    // The Mac's sleep holds a machine, but not for room, so it warns of nothing (ADR-0109).
    @Test func aSleepHoldIsNoRoomPause() async throws {
        let id = VirtualMachineID()
        source.setFree(100 * Self.gibibyte)
        source.set([listed(id, "dev", state: .paused, pause: .hostAsleep)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .state(.paused, detail: PauseReason.hostAsleep.description), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.freeReads >= 3 }
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func anAnswerOrAPauseWithdrawsAHang() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        var timing = Self.short
        timing.repeatAfter = .zero
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.last?.isWithdrawn == true }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            seen.count == 3 && seen.last?.isWithdrawn == false
        }
        source.set([listed(id, "dev", state: .paused, pause: .person)])
        note(notices, .state(.paused, detail: nil), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            seen.count == 4 && seen.last?.isWithdrawn == true
        }
    }

    @Test func anAgentsMachineGetsNoHangNotice() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "clone-1", creator: "claude")])
        let (clock, timing) = Self.onManualClock()
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "clone-1")
        try await settle(notices)
        clock.advance(by: Self.short.hangWait * 3)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func aFlappingGuestNotifiesOnceIn30Minutes() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        for _ in 0..<2 {
            note(notices, .guestUnresponsive, id, "dev")
            try await Task.sleep(for: Self.short.hangWait * 5)
            note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        }
        try await settle(notices)

        #expect(seen.filter { !$0.isWithdrawn }.count == 1)
    }

    // A guest that answered and hung again within the half hour is told once it ends, not never.
    @Test func aHangAgainWithinTheHalfHourIsToldWhenItEnds() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        var timing = Self.short
        timing.repeatAfter = .seconds(2)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 3 }

        let (first, again) = (seen[0], seen[2])
        #expect(again.id == .hang(id) && !again.isWithdrawn)
        #expect(again.date.timeIntervalSince(first.date) >= timing.repeatAfter.timeInterval - 0.05)
    }

    @Test func anAnswerBeforeTheHalfHourEndsTellsNothing() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        var timing = Self.short
        timing.repeatAfter = .milliseconds(500)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        note(notices, .guestUnresponsive, id, "dev")
        try await Task.sleep(for: timing.hangWait * 2)
        note(notices, .agentConnected(agent: "0.2.0"), id, "dev")
        try await Task.sleep(for: timing.repeatAfter * 2)
        try await settle(notices)

        #expect(seen.filter { !$0.isWithdrawn }.count == 1)
    }

    // MARK: - Room

    @Test func warnsUnderFourteenAndWithdrawsAtSixteen() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        source.setFree(UInt64(13.9 * Double(Self.gibibyte)))
        let (_, running) = makeNotices()
        defer { running.cancel() }

        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        #expect(seen.first?.id == .room && seen.first?.title == "Macintosh HD is almost full")
        #expect(
            seen.first?.subject == .roomRunningLow(volume: "Macintosh HD", free: UInt64(13.9 * Double(Self.gibibyte))))

        source.setFree(15 * Self.gibibyte)
        let reads = source.freeReads
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.freeReads >= reads + 3 }
        #expect(seen.count == 1)

        source.setFree(16 * Self.gibibyte)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        #expect(seen.last?.isWithdrawn == true)
    }

    @Test func aPauseForRoomNamesTheMachinesAndInstallations() async throws {
        let (dev, win) = (VirtualMachineID(), VirtualMachineID())
        let mark = 6 * Self.gibibyte
        source.set([listed(dev, "dev"), listed(win, "win11", installing: true)])
        source.setFree(5 * Self.gibibyte)
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }

        source.set([
            listed(dev, "dev", state: .paused, pause: .volumeLow(path: "/d/disk.img", resumesAt: mark)),
            listed(win, "win11", state: .paused, pause: .volumeLow(path: "/w/disk.img", resumesAt: mark)),
        ])
        note(notices, .state(.paused, detail: nil), dev, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        #expect(
            seen.last?.subject
                == .pausedForRoom(volume: "Macintosh HD", names: ["dev", "win11"], full: false, resumesAt: mark))
        #expect(seen.last?.id == .room)

        let full = NoticesTests()
        full.source.set([listed(dev, "dev", state: .paused, pause: .volumeFull(path: "/d/disk.img"))])
        full.source.setFree(1 << 20)
        let (_, other) = full.makeNotices()
        defer { other.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { full.seen.count == 1 }
        #expect(full.seen.first?.body.hasSuffix("once there is room.") == true)
        #expect(full.seen.first?.title == "dev paused for disk space")
    }

    // A Force Quit of the worker ends a machine paused for room without a running state between.
    @Test func aPauseForRoomGoesWhenItsMachineStopsOrItLifts() async throws {
        let id = VirtualMachineID()
        let paused = listed(
            id, "dev", state: .paused, pause: .volumeLow(path: "/d/disk.img", resumesAt: 6 * Self.gibibyte))
        source.set([paused])
        source.setFree(5 * Self.gibibyte)
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        #expect(seen.first?.title == "dev paused for disk space")

        source.set([NoticeMachine]())
        note(notices, .state(.stopped, detail: nil), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        #expect(seen.last?.id == .room && seen.last?.isWithdrawn == true)
        let reads = source.freeReads
        try await Task.sleep(for: Self.short.roomCheck * 5)
        #expect(source.freeReads == reads, "nothing is read while nothing runs")

        let lifted = NoticesTests()
        lifted.source.set([paused])
        lifted.source.setFree(5 * Self.gibibyte)
        let (other, otherRunning) = lifted.makeNotices()
        defer { otherRunning.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lifted.seen.count == 1 }
        lifted.source.setFree(20 * Self.gibibyte)
        lifted.source.set([lifted.listed(id, "dev")])
        lifted.note(other, .state(.running, detail: nil), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lifted.seen.count == 2 }
        #expect(lifted.seen.last?.id == .room && lifted.seen.last?.isWithdrawn == true)
    }

    @Test func almostFullComesBackOnlyAfter30Minutes() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        source.setFree(12 * Self.gibibyte)
        let (_, running) = makeNotices()
        defer { running.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        source.setFree(20 * Self.gibibyte)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }

        source.setFree(12 * Self.gibibyte)
        let reads = source.freeReads
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.freeReads >= reads + 3 }
        #expect(seen.count == 2)

        let again = NoticesTests()
        var timing = Self.short
        timing.repeatAfter = .milliseconds(50)
        again.source.set([again.listed(id, "dev")])
        again.source.setFree(12 * Self.gibibyte)
        let (_, other) = again.makeNotices(timing)
        defer { other.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { again.seen.count == 1 }
        again.source.setFree(20 * Self.gibibyte)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { again.seen.count == 2 }
        try await Task.sleep(for: .milliseconds(60))
        again.source.setFree(12 * Self.gibibyte)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { again.seen.count == 3 }
    }

    @Test func anInstallationAloneStartsTheRoomCheck() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "win11", installing: true)])
        let (_, running) = makeNotices()
        defer { running.cancel() }

        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.freeReads >= 2 }
    }

    @Test func theRoomCheckEndsWithTheRun() async throws {
        source.set([listed(VirtualMachineID(), "dev")])
        let (_, running) = makeNotices()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.freeReads >= 2 }

        running.cancel()
        try await Task.sleep(for: .milliseconds(100))
        let reads = source.freeReads
        try await Task.sleep(for: Self.short.roomCheck * 10)

        #expect(source.freeReads == reads)
    }

    // The source lists no machine from a spec file.
    @Test func readsNothingWhileNoLibraryMachineOrInstallationRuns() async throws {
        source.set([NoticeMachine]())
        source.setFree(1 << 20)
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .state(.running, detail: nil), VirtualMachineID(), "spec")
        try await settle(notices)
        try await Task.sleep(for: Self.short.roomCheck * 5)

        #expect(source.freeReads == 0)
        #expect(seen.isEmpty)
    }

    // MARK: - Diffs (ADR-0082 point 11)

    @Test func aDiffTakenAtAStopIsANotice() async throws {
        let id = VirtualMachineID()
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .workspaceDiffTaken(path: "/d/sbx-1.patch", changes: 2, returnPaths: 1, atStop: false), id, "sbx")
        let taken = event(
            .workspaceDiffTaken(path: "/d/sbx-2.patch", changes: 3, returnPaths: 0, atStop: true), id, "sbx")
        notices.note(taken)
        try await settle(notices)

        #expect(seen.map(\.id) == [.diff(taken.sequence, startedAt: Self.start)])
        #expect(
            seen.first?.subject
                == .diffTaken(machine: id, name: "sbx", path: "/d/sbx-2.patch", changes: 3, returnPaths: 0))
    }

    // ADR-0168: each comparison that found a share's return paths changed is told, with the files it found first.
    @Test func noticesTheReturnPathsAShareChanged() async throws {
        let id = VirtualMachineID()
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        let changes = (0..<30).map {
            ReturnPathChange(share: "repo", folder: "/r", path: "p\($0)/Makefile", kind: .added, groups: [.build])
        }
        let first = event(.returnPathsChanged(ReturnPathReport(moment: .sessionEnd, changes: changes)), id, "deb")
        let second = event(
            .returnPathsChanged(ReturnPathReport(moment: .stop, changes: [changes[0]], more: 2)), id, "deb")
        notices.note(first)
        notices.note(second)
        try await settle(notices)

        #expect(
            seen.map(\.id) == [
                .returnPaths(first.sequence, startedAt: Self.start),
                .returnPaths(second.sequence, startedAt: Self.start),
            ])
        #expect(
            seen.first?.subject
                == .returnPathsChanged(
                    machine: id, name: "deb", changes: Array(changes.prefix(Notice.shownReturnPaths)), count: 30))
        #expect(seen.last?.subject == .returnPathsChanged(machine: id, name: "deb", changes: [changes[0]], count: 3))
    }

    // ADR-0123 point 10: a machine left out at login is told until it runs or is deleted, and not once it runs.
    @Test func noticesAMachineThatDidNotStartAtLoginUntilItRuns() async throws {
        let (dev, ci) = (VirtualMachineID(), VirtualMachineID())
        let explanation = StartAtLogin.memoryRefusal(name: "dev", running: 16 << 30, host: 24 << 30)
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .notStartedAtLogin(explanation), dev, "dev")
        note(notices, .notStartedAtLogin(Explanation(problem: "ci failed.")), ci, "ci")
        try await settle(notices)
        #expect(seen.map(\.id) == [.login(dev), .login(ci)])
        #expect(seen.first?.subject == .notStartedAtLogin(machine: dev, name: "dev", explanation: explanation))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }

        note(notices, .state(.starting, detail: nil), dev, "dev")
        try await settle(notices)
        #expect(try await current(notices).filter { !$0.isWithdrawn }.map(\.id) == [.login(dev), .login(ci)])
        note(notices, .state(.running, detail: nil), dev, "dev")
        note(notices, .deleted, ci, "ci")
        try await settle(notices)
        #expect(try await current(notices).allSatisfy(\.isWithdrawn))

        // Announced after the machine's running report, as when the round read it still starting.
        let before = seen.count
        note(notices, .notStartedAtLogin(Explanation(problem: "dev is still starting.")), dev, "dev")
        try await settle(notices)
        #expect(seen.count == before, "nothing published")
        #expect(try await current(notices).allSatisfy(\.isWithdrawn))
    }

    // Event sequences start again with each osmatesd, and a delivered diff stays in Notification Center.
    @Test func diffsOfTwoOsmatesdRunsAtTheSameSequenceDiffer() async throws {
        let id = VirtualMachineID()
        var ids: [NoticeID] = []
        for start in [Self.start, Self.start.addingTimeInterval(60)] {
            let notices = Notices(source: source, presenter: presenter, timing: Self.short, startedAt: start)
            let running = Task { await notices.run() }
            defer { running.cancel() }
            notices.note(
                VirtualMachineEvent(
                    sequence: 7, machine: id, name: "sbx", date: start,
                    kind: .workspaceDiffTaken(path: "/d/sbx.patch", changes: 1, returnPaths: 0, atStop: true)))
            var page = NoticePage(startedAt: start, notices: [])
            for _ in 0..<200 where page.notices.isEmpty {
                page = try await notices.notices(after: nil, waiting: .milliseconds(50), delivering: true)
            }
            ids += page.notices.map(\.id)
        }

        #expect(ids == [.diff(7, startedAt: Self.start), .diff(7, startedAt: Self.start.addingTimeInterval(60))])
        #expect(Set(ids).count == 2)
    }

    // MARK: - Opening the app

    @Test func opensTheAppHiddenWhenNoAppFollows() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(
            notices, .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }
    }

    @Test func opensAtMostOncePer10Minutes() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        for index in 0..<3 {
            note(
                notices, .workspaceDiffTaken(path: "/d\(index)", changes: 1, returnPaths: 0, atStop: true),
                VirtualMachineID(), "s")
        }
        try await settle(notices)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }
        try await Task.sleep(for: .milliseconds(50))

        #expect(presenter.openings.count == 1)
    }

    @Test func opensAgainOnceOpenAgainPassed() async throws {
        var timing = Self.short
        timing.openAgain = .milliseconds(50)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(
            notices, .workspaceDiffTaken(path: "/d0", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s"
        )
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }
        try await Task.sleep(for: .milliseconds(60))
        note(
            notices, .workspaceDiffTaken(path: "/d1", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s"
        )
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 2 }
    }

    @Test func opensOnceTheAppStoppedFollowing() async throws {
        var timing = Self.short
        timing.appFollows = .milliseconds(50)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        _ = try await notices.notices(after: nil, waiting: .zero, delivering: true)
        try await Task.sleep(for: .milliseconds(60))
        note(
            notices, .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }
    }

    @Test func opensNoAppWhileOneFollowsOrNotificationsAreOff() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        _ = try await notices.notices(after: nil, waiting: .zero, delivering: true)
        note(
            notices, .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s")
        try await settle(notices)
        #expect(presenter.openings.isEmpty, "an app follows")

        var timing = Self.short
        timing.appFollows = .zero
        let off = NoticesTests()
        let (silenced, other) = off.makeNotices(timing)
        defer { other.cancel() }
        _ = try await silenced.notices(after: nil, waiting: .zero, delivering: false)
        off.note(
            silenced, .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(),
            "s")
        try await off.settle(silenced)
        try await Task.sleep(for: .milliseconds(50))
        #expect(off.presenter.openings.isEmpty, "macOS does not let the app notify")
    }

    // MARK: - The app's poll

    @Test func thePollIsAnsweredByAChangeAndRefusesAWaitOver30Seconds() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        await #expect(throws: ServiceError.invalidInput("A wait for notices lasts at most 30 seconds.")) {
            try await notices.notices(after: nil, waiting: .seconds(31), delivering: true)
        }
        let started = ContinuousClock.now
        let empty = try await notices.notices(after: nil, waiting: .milliseconds(50), delivering: true)
        #expect(empty.notices.isEmpty && empty.startedAt == Self.start)
        #expect(ContinuousClock.now - started >= .milliseconds(50))

        let waiting = Task { try await notices.notices(after: nil, waiting: .seconds(20), delivering: true) }
        try await Task.sleep(for: .milliseconds(50))
        let asked = ContinuousClock.now
        let taken = event(
            .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s")
        notices.note(taken)
        let page = try await waiting.value
        #expect(page.notices.map(\.id) == [.diff(taken.sequence, startedAt: Self.start)])
        #expect(ContinuousClock.now - asked < .seconds(10), "the change, not the wait's end")

        let later = try await notices.notices(after: page.notices.last?.sequence, waiting: .zero, delivering: true)
        #expect(later.notices.isEmpty)
    }

    // osmatesd numbers its notices from 1: an app still on an earlier one's learns of the restart from this page.
    @Test func aPollPastThisOsmatesdsSequenceIsAnsweredAtOnce() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        let asked = ContinuousClock.now
        let page = try await notices.notices(after: 40, waiting: .seconds(20), delivering: true)

        #expect(page.startedAt == Self.start && page.notices.isEmpty)
        #expect(ContinuousClock.now - asked < .seconds(10))
    }

    // Almost full turning into paused for room while the app posted the first: the pause stays due.
    @Test func handlingAnEarlierSequenceLeavesTheNoticePublishedAgainDue() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        source.setFree(12 * Self.gibibyte)
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        let taken = try #require(seen.first)

        source.set([
            listed(id, "dev", state: .paused, pause: .volumeLow(path: "/d/disk.img", resumesAt: 6 * Self.gibibyte))
        ])
        note(notices, .state(.paused, detail: nil), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        await notices.handleNotice(.room, sequence: taken.sequence)

        let room = try #require(try await current(notices).first { $0.id == .room })
        #expect(room.sequence > taken.sequence && !room.isHandled)
        #expect(room.title == "dev paused for disk space")
        await notices.handleNotice(.room, sequence: room.sequence)
        #expect(try await current(notices).first { $0.id == .room }?.isHandled == true)
    }

    @Test func aHandledNoticeStaysHandled() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        let taken = event(
            .workspaceDiffTaken(path: "/d", changes: 1, returnPaths: 0, atStop: true), VirtualMachineID(), "s")
        notices.note(taken)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !seen.isEmpty }

        let sequence = try #require(seen.first?.sequence)
        await notices.handleNotice(.diff(taken.sequence, startedAt: Self.start), sequence: sequence)
        await notices.handleNotice(.diff(taken.sequence, startedAt: Self.start), sequence: sequence)

        let page = try await notices.notices(after: nil, waiting: .zero, delivering: true)
        #expect(page.notices.map(\.isHandled) == [true])
    }

    @Test func keepsAtMost100() async throws {
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        for index in 0..<(Notice.kept + 5) {
            note(
                notices, .workspaceDiffTaken(path: "/d\(index)", changes: 1, returnPaths: 0, atStop: true),
                VirtualMachineID(), "s")
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { changes.value.count == Notice.kept + 5 }

        let page = try await notices.notices(after: nil, waiting: .zero, delivering: true)
        #expect(page.notices.count == Notice.kept)
        #expect(page.notices.first?.subject.path == "/d5")
    }
}

extension NoticeSubject {
    fileprivate var path: String? {
        if case .diffTaken(_, _, let path, _, _) = self { path } else { nil }
    }
}
