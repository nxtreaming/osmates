import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// osmatesd's recorder of agents' sessions: when a recording opens and closes, which screens it keeps and takes, its
// programs' casts, its budgets and its trail records (ADR-0101).
@Suite(.timeLimit(.minutes(1))) struct SessionRecorderTests {
    let store = FakeRecordingStore()
    let source = FakeRecordingSource()
    let audit = FakeAuditRecorder()
    let clock = TestClock()

    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1)))
    static let other = AgentSessionID.process(
        MachineOwner(processIdentifier: 600, startedAt: Date(timeIntervalSince1970: 1)))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on)
    static let limits = RecordingLimits(
        still: .milliseconds(20), settleLimit: .milliseconds(300), captureLimit: .milliseconds(500))

    init() {
        source.add(Self.machine)
        source.show(FakeRecordingSource.Shown(frame: 1, png: Self.png(1)), on: Self.machine.id)
    }

    static func png(_ number: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, number])
    }

    func recorder(_ limits: RecordingLimits = Self.limits, limitClock: any Clock<Duration> = SuspendingClock())
        -> SessionRecorder
    {
        let clock = clock
        return SessionRecorder(
            store: store, source: source, audit: audit, limits: limits, now: { clock.now }, limitClock: limitClock)
    }

    func call(
        _ seq: UInt64, _ op: String, tool: String = "input_actions", id: String? = nil, changes: Bool = false,
        startsJob: Bool = false, pointer: [RecordedPointer] = [], session: AgentSessionID = session,
        machine: AuditMachine = AuditMachine(name: "dev")
    ) -> RecordedCall {
        RecordedCall(
            session: session, actor: Self.actor, machine: machine, seq: seq,
            tool: AuditToolCall(name: tool, call: id ?? "\(seq)"), op: op, changesScreen: changes,
            startsJob: startsJob, program: startsJob ? "/bin/sh" : nil, pointer: pointer,
            morePointer: pointer.isEmpty ? 0 : 2)
    }

    func lease(paused: Bool = false, session: AgentSessionID = session) -> MachineLease {
        MachineLease(
            machine: Self.machine.id,
            holder: LeaseHolder(
                session: session, clientKey: "k", name: "claude-code",
                displayName: "claude-code"), acquiredAt: clock.now, pausedSince: paused ? clock.now : nil)
    }

    @discardableResult
    func hold(paused: Bool = false) -> MachineLease {
        let lease = lease(paused: paused)
        source.setLease(lease, of: Self.machine.id)
        return lease
    }

    func show(_ frame: UInt64, undrawn: String? = nil) {
        source.show(
            FakeRecordingSource.Shown(frame: frame, png: Self.png(UInt8(frame)), undrawn: undrawn), on: Self.machine.id)
    }

    // A request served as the router serves it.
    func serve(_ recorder: SessionRecorder, _ call: RecordedCall, _ reply: RecordedReply = .ok) async {
        await recorder.willServe(call)
        await recorder.served(call.seq, reply)
    }

    var id: RecordingID? { store.ids.first }

    var lines: [RecordingIndexLine] {
        id.map(store.lines(of:)) ?? []
    }

    // A file of the session's one recording.
    func file(_ name: String) throws -> Data {
        let id = try #require(self.id)
        return try #require(store.data(name, of: id), "\(name)")
    }

    func screens(_ cause: RecordingIndexLine.Cause? = nil) -> [RecordingIndexLine] {
        lines.filter { $0.type == .screen && (cause == nil || $0.cause == cause) }
    }

    func event(_ kind: VirtualMachineEvent.Kind) -> VirtualMachineEvent {
        VirtualMachineEvent(sequence: 1, machine: Self.machine.id, name: "dev", kind: kind)
    }

    func shot(_ frame: UInt8, bytes: Int? = nil) -> Screenshot {
        Screenshot(
            png: bytes.map { Data(repeating: frame, count: $0) } ?? Self.png(frame), width: 1280, height: 800,
            frame: Self.frame(UInt64(frame)))
    }

    // A frame of the fake source's one epoch.
    static func frame(_ number: UInt64) -> FrameID {
        FrameID(epoch: FakeRecordingSource.Shown.epoch, number: number)
    }

    var removed: [(id: RecordingID, reason: String)] {
        audit.recordings.compactMap { note in
            if case .removed(let id, _, let reason) = note { (id, reason) } else { nil }
        }
    }

    var closed: [RecordingNote] {
        audit.recordings.filter { if case .closed = $0 { true } else { false } }
    }

    // A closed recording an earlier osmatesd left, opened `daysAgo`.
    func seedClosed(daysAgo: Double, bytes: Int) throws -> RecordingID {
        let id = RecordingID()
        let date = clock.now.addingTimeInterval(-daysAgo * 24 * 60 * 60)
        let open = try RecordingIndexLine.open(at: date, seq: 1, by: Self.actor, machine: Self.machine).line
        let close = try RecordingIndexLine.close(at: date, reason: .sessionEnded, calls: 1, files: 1, bytes: 1).line
        store.seed(
            id, machine: Self.machine.id,
            files: [RecordingFiles.index: open + close, "screens/a.png": Data(count: bytes)])
        return id
    }

    // MARK: - Opening

    @Test func opensAtTheFirstThingItKeeps() async throws {
        let recorder = recorder()
        await recorder.willServe(call(10, "info", tool: "vm_info"))
        #expect(store.ids.isEmpty, "nothing is kept before the reply")
        await recorder.served(10, .ok)
        let id = try #require(self.id)
        let open = try #require(lines.first)
        #expect(open.type == .open && open.seq == 10 && open.by == Self.actor && open.machine == Self.machine)
        #expect(audit.recordings == [.opened(id, machine: Self.machine.audited, session: "500@1", setting: .on)])
        await serve(recorder, call(11, "info", tool: "vm_info"))
        #expect(store.ids == [id], "one recording a session and machine")
    }

    // The router gives a refusal and a question the same reply (DaemonRequestRecordingTests).
    @Test func recordsNothingForARefusedOrAskedCall() async {
        let recorder = recorder()
        hold()
        await serve(recorder, call(10, "perform", changes: true), .refused)
        await serve(recorder, call(11, "screenshot", tool: "screen_capture"), .refused)
        #expect(store.ids.isEmpty && audit.recordings.isEmpty && source.screenshots == 0)
    }

    @Test func recordsNothingOnAMachineThatIsOff() async {
        var machine = Self.machine
        machine.setting = .off
        source.add(machine)
        let recorder = recorder()
        hold()
        await serve(recorder, call(10, "screenshot"), .screenshot(Screenshot(png: Self.png(1), width: 1, height: 1)))
        await recorder.leaseStarted(lease(), screen: true)
        await serve(recorder, call(11, "perform", changes: true))
        #expect(store.ids.isEmpty && audit.recordings.isEmpty)
    }

    @Test func readsAMachinesSettingOnceUntilItChanges() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        await serve(recorder, call(11, "info"))
        #expect(source.lookups == 1)
        recorder.note(event(.settingsChanged))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { source.lookups == 2 }
        await serve(recorder, call(12, "info"))
        #expect(source.lookups == 2)
    }

    // MARK: - OSMates' own screens

    @Test func takesAScreenWhenTheSessionsLeaseStarts() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        let screen = try #require(screens(.lease).first)
        #expect(
            screen.seq == 20 && screen.frame == Self.frame(1) && lines.first?.type == .open && lines.first?.seq == 20)
    }

    @Test func startsHeldWhenTheLeaseIsAlreadyPaused() async {
        let recorder = recorder()
        let lease = hold(paused: true)
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        #expect(lines.map(\.type) == [.open] && source.screenshots == 0)
    }

    @Test func opensWithoutAScreenOnAMachineThatShowsNone() async {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: false)
        #expect(lines.map(\.type) == [.open] && source.screenshots == 0)
    }

    @Test func takesNoScreenOfItsOwnWithoutTheLease() async throws {
        let recorder = recorder()
        let shot = Screenshot(png: Self.png(7), width: 1280, height: 800, frame: Self.frame(7))
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot))
        await serve(recorder, call(6, "startProcess", tool: "vm_exec", changes: true))
        try await Task.sleep(for: .milliseconds(150))
        #expect(screens().map(\.cause) == [.agent] && source.screenshots == 0)
    }

    @Test func takesNoAfterScreenWhileThePersonHoldsControl() async throws {
        let recorder = recorder()
        hold(paused: true)
        let shot = Screenshot(png: Self.png(7), width: 1280, height: 800, frame: Self.frame(7))
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot))
        show(8)
        await serve(recorder, call(6, "perform", changes: true))
        try await Task.sleep(for: .milliseconds(150))
        #expect(screens().map(\.cause) == [.agent] && source.screenshots == 0)
    }

    @Test func takesAResumedScreenWhenThePersonGivesTheMachineBack() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        await recorder.served(20, .failed)
        show(5)
        recorder.note(event(.controlResumed(holder: "claude-code")))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !screens(.resumed).isEmpty }
        #expect(screens(.resumed).first?.seq == nil && screens(.resumed).first?.frame == Self.frame(5))
    }

    @Test func keepsTheScreenTheAgentGotWithItsSeq() async throws {
        let recorder = recorder()
        let shot = Screenshot(png: Self.png(9), width: 1280, height: 800, frame: Self.frame(9))
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot))
        let screen = try #require(screens().first)
        let sha256 = AuditDigest.sha256Hex(shot.png)
        #expect(screen.cause == .agent && screen.seq == 5 && screen.sha256 == sha256 && screen.frame == Self.frame(9))
        #expect(screen.file == "screens/\(sha256).png")
        #expect(try file("screens/\(sha256).png") == shot.png)
    }

    @Test func takesAnAfterScreenOnceTheDisplayIsStill() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        await recorder.served(20, .failed)
        source.holdStableWaits(true)
        show(2)
        await serve(recorder, call(21, "perform", changes: true))
        try await Task.sleep(for: .milliseconds(50))
        #expect(screens(.after).isEmpty, "the display is not still yet")
        source.releaseStableWaits()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !screens(.after).isEmpty }
        #expect(screens(.after).first?.seq == 21 && screens(.after).first?.frame == Self.frame(2))
    }

    // A start of the worker or a guest restart can bring a number back in another epoch, which is another picture
    // (ADR-0108).
    @Test func takesAScreenOfAnotherEpochAtTheSameNumber() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        await recorder.served(20, .ok)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screens(.lease).count == 1 }
        let other = FrameID(epoch: FakeRecordingSource.Shown.epoch.next(), number: 1)
        source.show(FakeRecordingSource.Shown(frame: other, png: Self.png(2)), on: Self.machine.id)
        await serve(recorder, call(21, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screens(.after).count == 1 }
        #expect(screens(.lease).first?.frame == Self.frame(1) && screens(.after).first?.frame == other)
    }

    @Test func takesThePendingScreenBeforeAChangeOfAnotherCall() async throws {
        let recorder = recorder()
        hold()
        source.holdStableWaits(true)
        await serve(recorder, call(30, "perform", changes: true))
        show(3)
        try await Task.sleep(for: .milliseconds(20))
        await recorder.willServe(call(31, "perform", changes: true))
        #expect(screens(.after).map(\.seq) == [30], "taken before the next call acts")
    }

    // The capture and its limit count on a clock only the test moves.
    @Test func keepsTheHoldOfOneCallShort() async throws {
        let manual = ManualClock()
        source.clock = manual
        var limits = Self.limits
        limits.captureLimit = .seconds(2)
        let recorder = recorder(limits, limitClock: manual)
        hold()
        source.delayCaptures(.seconds(1))
        show(4)
        await serve(recorder, call(40, "perform", id: "9", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            source.screenshots == 1 && manual.sleepers > 0
        }
        // The key down's screen is being taken, for 1 s; the key up does not wait for it.
        let keyUp = manual.now
        try await value(of: Task { await serve(recorder, call(41, "perform", id: "9", changes: true)) })
        #expect(keyUp.duration(to: manual.now) < .milliseconds(500), "a key up of the same call waits for nothing")
        manual.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !screens(.after).isEmpty }
    }

    // Before the display is still, a request of the same call moves the pending screen after itself.
    @Test func movesThePendingScreenAfterItsOwnCallsNextRequest() async throws {
        let recorder = recorder()
        hold()
        source.holdStableWaits(true)
        show(5)
        await serve(recorder, call(42, "perform", id: "10", changes: true))
        await serve(recorder, call(43, "perform", id: "10", changes: true))
        source.releaseStableWaits()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screens(.after).map(\.seq) == [43] }
    }

    @Test func usesTheAgentsScreenshotAsThePendingAfterScreen() async throws {
        let recorder = recorder()
        hold()
        source.holdStableWaits(true)
        await serve(recorder, call(40, "perform", changes: true))
        let shot = Screenshot(png: Self.png(6), width: 1280, height: 800, frame: Self.frame(6))
        await serve(recorder, call(41, "screenshot", tool: "screen_capture"), .screenshot(shot))
        source.releaseStableWaits()
        try await Task.sleep(for: .milliseconds(100))
        #expect(screens().map(\.cause) == [.agent] && screens().first?.after == 40 && source.screenshots == 0)
    }

    @Test func leavesThePendingScreenForAnotherCallsRead() async throws {
        let recorder = recorder()
        hold()
        source.holdStableWaits(true)
        await serve(recorder, call(50, "perform", changes: true))
        show(5)
        await serve(recorder, call(51, "info", tool: "vm_info"))
        #expect(screens(.after).isEmpty)
        source.releaseStableWaits()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screens(.after).map(\.seq) == [50] }
    }

    @Test func skipsAnAfterScreenOnAnUnchangedFrame() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "perform", changes: true))
        await recorder.leaseStarted(lease, screen: true)
        await recorder.served(20, .ok)
        try await Task.sleep(for: .milliseconds(150))
        #expect(screens().map(\.cause) == [.lease] && source.screenshots == 1)
    }

    @Test func forgetsTheLastFrameWhenTheMachinesStateChanges() async throws {
        let recorder = recorder()
        let lease = hold()
        await recorder.willServe(call(20, "info"))
        await recorder.leaseStarted(lease, screen: true)
        await recorder.served(20, .ok)
        recorder.note(event(.state(.running, detail: "restarted")))
        try await Task.sleep(for: .milliseconds(50))
        await serve(recorder, call(21, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screens(.after).count == 1 }
        #expect(screens(.after).first?.frame == Self.frame(1), "frame 1 names another picture after the restart")
    }

    @Test func writesMissedWithoutWaitingWhenTheWindowIsUndrawn() async throws {
        let recorder = recorder()
        hold()
        show(2, undrawn: "macOS draws no window of the machine")
        await serve(recorder, call(20, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.what == "screen" && missed.reason == "macOS draws no window of the machine")
        #expect(source.stableWaits == 0 && source.screenshots == 0)
    }

    @Test func takesNoAfterScreenAfterAReadOrAGuestRead() async throws {
        let recorder = recorder()
        hold()
        show(3)
        await serve(recorder, call(20, "info", tool: "vm_info"))
        await serve(recorder, call(21, "readFile", tool: "vm_read_file"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(screens().isEmpty && source.stableWaits == 0)
    }

    @Test func storesAnUnchangedScreenOnce() async throws {
        let recorder = recorder()
        let shot = Screenshot(png: Self.png(9), width: 1280, height: 800, frame: Self.frame(9))
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot))
        await serve(recorder, call(6, "screenshot", tool: "screen_capture"), .screenshot(shot))
        #expect(screens().count == 2)
        let id = try #require(self.id)
        #expect(store.files(of: id).filter { $0.hasPrefix("screens/") }.count == 1)
    }

    // The worker never answers the capture; the request waits for it until the limit passes on a clock only the test
    // moves, and no longer.
    @Test func boundsTheCaptureBeforeARequestTo2Seconds() async throws {
        #expect(RecordingLimits().captureLimit == .seconds(2))
        let limitClock = ManualClock()
        let recorder = recorder(limitClock: limitClock)
        hold()
        source.holdStableWaits(true)
        source.holdCaptures(true)
        defer { source.holdCaptures(false) }
        show(2)
        await serve(recorder, call(30, "perform", changes: true))
        let served = Locked(false)
        let serving = Task {
            await recorder.willServe(call(31, "perform", changes: true))
            served.withLock { $0 = true }
        }

        try await eventually(every: .milliseconds(5)) { limitClock.sleepers == 1 }
        limitClock.advance(by: Self.limits.captureLimit - .milliseconds(1))
        #expect(limitClock.sleepers == 1, "the capture's limit has not passed")
        #expect(!served.value, "the request waits for the capture")
        limitClock.advance(by: .milliseconds(1))
        await serving.value
        #expect(source.endedScreenshots == 0, "the capture still waits for the worker")
    }

    // The worker never answers the lease's capture: past the limit on a clock only the test moves, the capture is
    // cancelled, the recording says why, and the capture keeps nothing.
    @Test func boundsTheLeaseScreenToTheCaptureLimit() async throws {
        let limitClock = ManualClock()
        let recorder = recorder(limitClock: limitClock)
        let lease = hold()
        source.holdCaptures(true)
        defer { source.holdCaptures(false) }
        await recorder.willServe(call(20, "perform", changes: true))
        let starting = Task { await recorder.leaseStarted(lease, screen: true) }

        try await eventually(every: .milliseconds(5)) { limitClock.sleepers == 1 }
        limitClock.advance(by: Self.limits.captureLimit)
        await starting.value
        // A held screenshot ends only when its capture is cancelled.
        try await eventually(every: .milliseconds(5)) { source.endedScreenshots == 1 }
        let missed = lines.filter { $0.type == .missed }
        #expect(missed.count == 1 && missed.first?.reason?.hasPrefix("the capture took longer") == true, "\(missed)")
        #expect(screens(.lease).isEmpty, "the capture past its limit keeps nothing")
    }

    // The person may take the machine while OSMates' own screen is being taken.
    @Test func keepsNoScreenTakenAsThePersonTookTheMachine() async throws {
        var limits = Self.limits
        limits.captureLimit = .seconds(2)
        let recorder = recorder(limits)
        let lease = hold()
        source.delayCaptures(.milliseconds(300))
        await recorder.willServe(call(20, "perform", changes: true))
        async let started: Void = recorder.leaseStarted(lease, screen: true)
        try await Task.sleep(for: .milliseconds(100))
        hold(paused: true)
        await started
        #expect(screens().isEmpty && source.screenshots == 1)
    }

    // MARK: - What the agent received

    @Test func keepsTheTreeTheAgentRead() async throws {
        let recorder = recorder()
        let tree = AccessibilityTree(
            displayWidth: 1280, displayHeight: 800, scope: .focused,
            elements: [AccessibilityElement(ref: "k1", depth: 0, role: .window, native: "Window", name: "Notepad")],
            walked: 1)
        await serve(recorder, call(8, "accessibilityTree", tool: "screen_elements"), .tree(tree))
        let line = try #require(lines.first { $0.type == .tree })
        let data = try file("trees/8.json")
        #expect(line.file == "trees/8.json" && line.sha256 == AuditDigest.sha256Hex(data) && line.seq == 8)
        #expect(try JSONDecoder().decode(AccessibilityTree.self, from: data) == tree)
    }

    @Test func keepsThePointerPointsOfAPerform() async throws {
        let recorder = recorder()
        let pointer = [RecordedPointer(action: .click, x: 3, y: 4, button: .left, count: 2)]
        await serve(recorder, call(9, "perform", pointer: pointer))
        let input = try #require(lines.first { $0.type == .input })
        #expect(input.pointer == pointer && input.more == 2 && input.seq == 9)
    }

    // MARK: - Programs

    func status(_ job: JobID, exit: Int32? = 0, state: JobState = .succeeded) -> JobStatus {
        JobStatus(
            id: job, kind: .execute, summary: "", machine: "dev", state: state,
            result: exit.map { .process(GuestProcessState(isRunning: false, exitCode: $0)) })
    }

    @Test func writesAProgramsOutputBeforeTheCallsReply() async throws {
        let recorder = recorder()
        let job = JobID()
        await recorder.willServe(call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("hi\n".utf8))
        let cast = try #require(lines.first { $0.type == .cast })
        #expect(cast.job == job && cast.seq == 60 && cast.file == "exec/\(job).cast")
        let text = String(decoding: try file("exec/\(job).cast"), as: UTF8.self)
        #expect(text.contains(#""title":"/bin/sh""#) && text.hasSuffix(#""o","hi\r\n"]"# + "\n"))
        await recorder.served(60, .ok)
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardError, Data("e".utf8))
        #expect(store.ids.count == 1 && lines.filter { $0.type == .cast }.count == 1)
    }

    @Test func endsACastWithItsExit() async throws {
        let recorder = recorder()
        let job = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("x".utf8))
        await recorder.jobEnded(AuditTicket(1, seq: 60), status(job, exit: 3))
        let data = try file("exec/\(job).cast")
        #expect(String(decoding: data, as: UTF8.self).hasSuffix(#""m","exit 3"]"# + "\n"))
        let end = try #require(lines.first { $0.type == .castEnd })
        #expect(end.end == "exit 3" && end.sha256 == AuditDigest.sha256Hex(data) && end.kept == UInt64(data.count))
        #expect(end.seen == 1 && end.removed == 0 && end.job == job)
    }

    static let ends: [(JobState, JobResult?, String)] = [
        (.failed, .process(GuestProcessState(isRunning: false, signal: 9)), "signal 9"),
        (.failed, .process(GuestProcessState(isRunning: false, exitCode: 1, timedOut: true)), "timed out"),
        (.cancelled, .process(GuestProcessState(isRunning: false, exitCode: 0)), "cancelled"),
        (
            .failed,
            .run(
                RunResult(
                    clone: "c", machine: VirtualMachineID(), exit: GuestProcessState(isRunning: false, exitCode: 2),
                    copiedOut: [])),
            "exit 2"
        ),
        (.failed, nil, "failed"),
    ]

    @Test(arguments: SessionRecorderTests.ends.indices)
    func endsACastWithHowItsJobEnded(_ index: Int) async throws {
        let (state, result, marker) = Self.ends[index]
        let recorder = recorder()
        let job = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("x".utf8))
        let status = JobStatus(id: job, kind: .execute, summary: "", machine: "dev", state: state, result: result)
        await recorder.jobEnded(AuditTicket(1, seq: 60), status)
        let data = String(decoding: try file("exec/\(job).cast"), as: UTF8.self)
        #expect(data.hasSuffix(#""m",""# + marker + #""]"# + "\n"), "\(data)")
        #expect(lines.first { $0.type == .castEnd }?.end == marker)
    }

    @Test func cutsACastAndKeepsTakingScreens() async throws {
        var limits = Self.limits
        limits.cast = 200
        limits.output = 400
        let recorder = recorder(limits)
        let first = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        for _ in 0..<10 {
            await recorder.output(
                AuditTicket(1, seq: 60), job: first, .standardOutput, Data(String(repeating: "a", count: 40).utf8))
        }
        let cast = String(decoding: try file("exec/\(first).cast"), as: UTF8.self)
        #expect(cast.contains(#""m","output cut"]"#))
        let second = JobID()
        await serve(recorder, call(61, "exec", tool: "vm_exec", startsJob: true))
        for _ in 0..<10 {
            await recorder.output(
                AuditTicket(2, seq: 61), job: second, .standardOutput, Data(String(repeating: "b", count: 40).utf8))
        }
        #expect(lines.filter { $0.type == .capped }.map(\.budget) == [.output], "one line for the spent budget")
        let shot = Screenshot(png: Self.png(9), width: 1280, height: 800, frame: Self.frame(9))
        await serve(recorder, call(62, "screenshot", tool: "screen_capture"), .screenshot(shot))
        #expect(screens(.agent).count == 1, "output past its budget still takes screens")
        await recorder.jobEnded(AuditTicket(2, seq: 61), status(second))
        #expect(lines.last { $0.type == .castEnd }?.seen == 400)
    }

    // Without budget or room for its header, a job's cast is not in the index, so every file the index names is there.
    @Test func listsNoCastWithoutItsHeader() async throws {
        var limits = Self.limits
        limits.output = 100
        let recorder = recorder(limits)
        let first = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(
            AuditTicket(1, seq: 60), job: first, .standardOutput, Data(String(repeating: "a", count: 300).utf8))
        let second = JobID()
        await serve(recorder, call(61, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(2, seq: 61), job: second, .standardOutput, Data("b".utf8))
        await recorder.jobEnded(AuditTicket(2, seq: 61), status(second))
        #expect(lines.filter { $0.type == .cast }.map(\.job) == [first])
        #expect(!lines.contains { $0.type == .castEnd && $0.job == second })
        let id = try #require(self.id)

        store.setRoom((6 << 30) - 1)
        let third = JobID()
        await serve(recorder, call(62, "exec", tool: "vm_exec", startsJob: true, session: Self.other))
        await recorder.output(AuditTicket(3, seq: 62), job: third, .standardOutput, Data("c".utf8))
        let other = try #require(store.ids.first { $0 != id })
        #expect(!store.lines(of: other).contains { $0.type == .cast })
        #expect(store.lines(of: other).contains { $0.type == .missed && $0.what == "output" })
        for recording in [id, other] {
            for cast in store.lines(of: recording) where cast.type == .cast {
                #expect(store.data(cast.file ?? "", of: recording) != nil, "\(cast)")
            }
        }
    }

    @Test func writesNoMediaBelowTheFreeRoomAndSaysSoOnce() async throws {
        #expect(RecordingLimits().freeRoom == 6 << 30)
        let recorder = recorder()
        store.setRoom((6 << 30) - 1)
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot(5)))
        await serve(recorder, call(6, "screenshot", tool: "screen_capture"), .screenshot(shot(6)))
        let id = try #require(self.id)
        #expect(store.files(of: id).filter { $0.hasPrefix("screens/") }.isEmpty)
        #expect(lines.filter { $0.type == .missed }.map(\.what) == ["screens"])
        store.setRoom(1 << 40)
        await serve(recorder, call(7, "screenshot", tool: "screen_capture"), .screenshot(shot(7)))
        #expect(screens(.agent).map(\.seq) == [7])
        store.setRoom((6 << 30) - 1)
        await serve(recorder, call(8, "screenshot", tool: "screen_capture"), .screenshot(shot(8)))
        #expect(lines.filter { $0.type == .missed }.count == 2, "said again after a write went through")
    }

    @Test func capsScreensAndTreesButNotOutput() async throws {
        var limits = Self.limits
        limits.screens = 8
        let recorder = recorder(limits)
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot(5)))
        let tree = AccessibilityTree(displayWidth: 1280, displayHeight: 800, scope: .focused, elements: [], walked: 0)
        await serve(recorder, call(6, "accessibilityTree", tool: "screen_elements"), .tree(tree))
        await serve(recorder, call(7, "screenshot", tool: "screen_capture"), .screenshot(shot(7)))
        let job = JobID()
        await serve(recorder, call(8, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 8), job: job, .standardOutput, Data("out".utf8))
        #expect(lines.filter { $0.type == .capped }.map(\.budget) == [.screens])
        #expect(screens().map(\.seq) == [5] && !lines.contains { $0.type == .tree })
        #expect(lines.contains { $0.type == .cast && $0.job == job })
    }

    @Test func endsOpenCastsAtClose() async throws {
        let recorder = recorder()
        let job = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("x".utf8))
        await recorder.sessionEnded(Self.session)
        let data = try file("exec/\(job).cast")
        #expect(String(decoding: data, as: UTF8.self).hasSuffix(#""m","recording closed"]"# + "\n"))
        #expect(lines.suffix(2).map(\.type) == [.castEnd, .close])
        await recorder.jobEnded(AuditTicket(1, seq: 60), status(job))
        #expect(lines.last?.type == .close, "nothing follows the close")
    }

    // A job outlives its session; its later output, a reply that comes late and a lease open nothing more.
    @Test func opensNothingForASessionThatEnded() async throws {
        let recorder = recorder()
        let job = JobID()
        await serve(recorder, call(60, "exec", tool: "vm_exec", startsJob: true))
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("x".utf8))
        await recorder.willServe(call(61, "info", tool: "vm_info"))
        await recorder.sessionEnded(Self.session)
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("y".utf8))
        await recorder.served(61, .ok)
        await recorder.leaseStarted(hold(), screen: true)
        await recorder.willServe(call(62, "info", tool: "vm_info"))
        await recorder.served(62, .ok)
        await recorder.jobEnded(AuditTicket(1, seq: 60), status(job))
        #expect(store.ids.count == 1 && lines.last?.type == .close)
        #expect(audit.recordings.count == 2, "one opening and its close")
    }

    // MARK: - Closing

    @Test func closesAtTheSessionsEndWithTheIndexDigestInTheTrail() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info", id: "1"))
        await serve(recorder, call(11, "info", id: "2"))
        await recorder.sessionEnded(Self.session)
        let id = try #require(self.id)
        let close = try #require(lines.last)
        #expect(close.type == .close && close.closeReason == .sessionEnded && close.calls == 2)
        let index = try #require(store.data(RecordingFiles.index, of: id))
        #expect(
            audit.recordings.last
                == .closed(
                    id, machine: Self.machine.audited, reason: .sessionEnded, calls: 2, files: 0,
                    bytes: close.bytes ?? 0, sha256: AuditDigest.sha256Hex(index)))
    }

    @Test func closesEveryRecordingBeforeTheTrailCloses() async throws {
        let auditStore = FakeAuditStore()
        let trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "me"))
        await trail.open()
        var second = Self.machine
        second.id = VirtualMachineID()
        second.name = "web"
        source.add(second)
        let recorder = SessionRecorder(store: store, source: source, audit: trail, limits: Self.limits)
        await serve(recorder, call(10, "info"))
        await serve(recorder, call(11, "info", machine: AuditMachine(name: "web")))
        await recorder.closeAll(.osmatesdExit)
        await trail.close()
        let closed = auditStore.records.filter { $0.op == "recordingClosed" }
        #expect(closed.count == 2 && closed.allSatisfy { $0.detail["reason"] == "osmatesdExit" })
    }

    @Test func closesWhenTheSettingTurnsOff() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        var off = Self.machine
        off.setting = .off
        source.add(off)
        recorder.note(event(.settingsChanged))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.last?.closeReason == .settingOff }
        await serve(recorder, call(11, "info"))
        #expect(store.ids.count == 1, "nothing opens while it is off")
    }

    @Test func closesWhenTheMachineIsDeletedAndKeepsTheRecording() async throws {
        let recorder = recorder()
        await serve(recorder, call(10, "info"))
        source.remove(Self.machine.id)
        recorder.note(event(.deleted))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            lines.last?.closeReason == .machineDeleted
        }
        #expect(store.ids.count == 1)
    }

    @Test func rollsAfter24HoursOr10000Calls() async throws {
        var limits = Self.limits
        limits.rollCalls = 2
        let recorder = recorder(limits)
        await serve(recorder, call(10, "info", id: "1"))
        await serve(recorder, call(11, "info", id: "2"))
        await serve(recorder, call(12, "info", id: "3"))
        #expect(store.ids.count == 2)
        #expect(audit.recordings.contains { if case .closed(_, _, .rolled, 2, _, _, _) = $0 { true } else { false } })
        clock.advance(minutes: 24 * 60)
        await serve(recorder, call(13, "info", id: "4"))
        #expect(store.ids.count == 3)
        #expect(RecordingLimits().rollCalls == 10_000 && RecordingLimits().roll == 24 * 60 * 60)
    }

    // While the roll's close waits for the trail, another keep opens the next recording; the roll takes it.
    @Test func opensOneRecordingWhenTwoKeepsMeetARoll() async throws {
        var limits = Self.limits
        limits.rollCalls = 1
        let recorder = recorder(limits)
        await serve(recorder, call(10, "info", id: "1"))
        audit.delayRecordings(.milliseconds(200))
        async let first: Void = serve(recorder, call(11, "info", id: "2"))
        async let second: Void = serve(recorder, call(12, "info", id: "3"))
        _ = await (first, second)
        #expect(store.ids.count == 2, "\(store.ids)")
        #expect(audit.recordings.filter { if case .opened = $0 { true } else { false } }.count == 2)
    }

    @Test func closesOrphansAndTheirCastsAtStart() async throws {
        let id = RecordingID()
        let job = JobID()
        let open = try RecordingIndexLine.open(at: clock.now, seq: 3, by: Self.actor, machine: Self.machine).line
        let cast = try RecordingIndexLine.cast(at: clock.now, seq: 4, job: job, file: "exec/\(job).cast").line
        store.seed(
            id, machine: Self.machine.id,
            files: [RecordingFiles.index: open + cast, "exec/\(job).cast": Data("{\"version\":2}\n".utf8)])
        let recorder = recorder()
        await recorder.start()
        let lines = store.lines(of: id)
        #expect(lines.suffix(2).map(\.type) == [.castEnd, .close] && lines.last?.closeReason == .leftOpen)
        let data = try #require(store.data("exec/\(job).cast", of: id))
        #expect(String(decoding: data, as: UTF8.self).hasSuffix(#""m","recording closed"]"# + "\n"))
        #expect(lines.first { $0.type == .castEnd }?.sha256 == AuditDigest.sha256Hex(data))
        guard case .closed(id, _, .leftOpen, nil, _, _, let sha256)? = audit.recordings.last else {
            Issue.record("\(audit.recordings)")
            return
        }
        let index = try #require(store.data(RecordingFiles.index, of: id))
        #expect(sha256 == AuditDigest.sha256Hex(index))
        #expect(store.prepared == 1)
    }

    // A power loss can tear the last line; its close is a line of its own, so the next osmatesd finds it closed.
    @Test func closesATornIndexOnce() async throws {
        let id = RecordingID()
        let open = try RecordingIndexLine.open(at: clock.now, seq: 3, by: Self.actor, machine: Self.machine).line
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.index: open + Data("{\"type\":\"scr".utf8)])
        await recorder().start()
        #expect(store.lines(of: id).last?.closeReason == .leftOpen)
        await recorder().start()
        #expect(closed.count == 1, "\(closed)")
        let index = try #require(store.data(RecordingFiles.index, of: id))
        guard case .closed(_, _, _, _, _, _, let sha256)? = closed.first else { return }
        #expect(sha256 == AuditDigest.sha256Hex(index))
    }

    // Another process of the person's may have written the index: osmatesd ends a cast or a video only under the name it
    // gives it, so a `..` or another job's cast is left alone (ADR-0101 point 10).
    @Test func closesOnlyTheCastsAndVideosUnderTheirOwnNames() async throws {
        let id = RecordingID()
        let (job, outside, other) = (JobID(), JobID(), JobID())
        let index = [
            RecordingIndexLine.open(at: clock.now, seq: 3, by: Self.actor, machine: Self.machine),
            .cast(at: clock.now, seq: 4, job: job, file: RecordingFiles.cast(job)),
            .cast(at: clock.now, seq: 5, job: outside, file: "../x"),
            .cast(at: clock.now, seq: 6, job: other, file: RecordingFiles.cast(job)),
            .video(at: clock.now, file: "../y.mp4"),
        ]
        store.seed(
            id, machine: Self.machine.id,
            files: [
                RecordingFiles.index: try index.reduce(Data()) { $0 + (try $1.line) },
                RecordingFiles.cast(job): Data("{\"version\":2}\n".utf8),
            ])
        await recorder().start()
        #expect(store.files(of: id) == [RecordingFiles.cast(job), RecordingFiles.index])
        let lines = store.lines(of: id)
        #expect(lines.filter { $0.type == .castEnd }.map(\.job) == [job])
        #expect(!lines.contains { $0.type == .videoEnd } && lines.last?.closeReason == .leftOpen)
        let cast = String(decoding: try #require(store.data(RecordingFiles.cast(job), of: id)), as: UTF8.self)
        #expect(cast.components(separatedBy: "recording closed").count == 2, "one marker")
    }

    @Test func goesOnWhenTheStoreFails() async throws {
        let recorder = recorder()
        hold()
        await serve(recorder, call(10, "info"))
        store.fail("No space left on device", files: "screens/")
        let shot = Screenshot(png: Self.png(9), width: 1280, height: 800, frame: Self.frame(9))
        await serve(recorder, call(11, "screenshot", tool: "screen_capture"), .screenshot(shot))
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.seq == 11 && missed.reason == "No space left on device")
        store.fail("No space left on device")
        await serve(recorder, call(12, "perform", changes: true))
        await recorder.sessionEnded(Self.session)
        #expect(audit.recordings.count == 2, "the trail still hears of the close")
    }

    @Test func prunesByAgeAndCapWithATrailNote() async throws {
        var limits = Self.limits
        limits.total = 1200
        let old = try seedClosed(daysAgo: 15, bytes: 10)
        let big = try seedClosed(daysAgo: 2, bytes: 700)
        let young = try seedClosed(daysAgo: 1, bytes: 500)
        let recorder = recorder(limits)
        await recorder.start()
        #expect(store.ids == [young])
        #expect(removed.map(\.id) == [old, big] && removed.map(\.reason) == ["age", "total"])
    }

    @Test func prunesEveryIntervalWithoutAClose() async throws {
        var limits = Self.limits
        limits.pruneInterval = .milliseconds(50)
        let aging = try seedClosed(daysAgo: 13.5, bytes: 10)
        let recorder = recorder(limits)
        await recorder.start()
        #expect(store.ids == [aging])
        clock.advance(minutes: 24 * 60)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { store.ids.isEmpty }
        #expect(removed.map(\.id) == [aging] && removed.map(\.reason) == ["age"])
        await recorder.closeAll(.osmatesdExit)
    }

    @Test func prunesAtEachClose() async throws {
        let older = try seedClosed(daysAgo: 2, bytes: 700)
        var limits = Self.limits
        limits.total = try #require(try store.list().first?.bytes) + 100
        let recorder = recorder(limits)
        await recorder.start()
        #expect(store.ids == [older])
        await serve(recorder, call(5, "screenshot", tool: "screen_capture"), .screenshot(shot(5, bytes: 400)))
        await recorder.sessionEnded(Self.session)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !store.ids.contains(older) }
        #expect(removed.first?.id == older && removed.first?.reason == "total", "\(removed)")
    }
}
