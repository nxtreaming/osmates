import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A device's view in the worker: its socket's marks, the picture's messages, its input as the person's through the
// gate, and its end (ADR-0174 points 1, 9 and 12).
@Suite(.timeLimit(.minutes(1))) struct RemoteViewsTests {
    let engine = FakeEngine()
    let channels = MadeChannels()

    var spec: VirtualMachineSpec {
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1280, height: 800)
        return spec
    }

    func running(_ spec: VirtualMachineSpec? = nil, room: Int? = nil) async throws -> (
        VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator
    ) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let channels = channels
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], guestAgents: .success(FakeGuestAgent.packages),
            viewChannels: {
                let channel = FakeViewChannel(room: room)
                channels.made.withLock { $0.append(channel) }
                var descriptors: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw CocoaError(.fileNoSuchFile) }
                close(descriptors[1])
                return (channel, FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true))
            })
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        // A test may run a second machine on the same engine.
        let machine = try #require(engine.machines.last)
        return (runner, machine, run, coordinator)
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    func epoch(of machine: FakeMachine) async throws -> DisplayEpoch {
        try await machine.displayState().frame.epoch
    }

    func newestMark(_ channel: FakeViewChannel) -> UInt64 {
        channel.written.compactMap { if case .mark(let ms) = $0 { ms } else { nil } }.last ?? 0
    }

    func done(_ channel: FakeViewChannel) -> UInt64? {
        channel.written.compactMap { if case .inputDone(let through) = $0 { through } else { nil } }.last
    }

    func ended(_ channel: FakeViewChannel) -> RemoteViewEnd? {
        channel.written.compactMap { if case .ended(let end) = $0 { end } else { nil } }.last
    }

    // MARK: - Opening

    @Test func aViewStartsWithAMarkAndTheLeaseThenCarriesItsPicture() async throws {
        let (runner, machine, run, _) = try await running()
        let view = UUID()

        _ = try await runner.openView(view, viewer: "Studio")

        let channel = try #require(channels.made.withLock { $0.first })
        #expect(channel.written.first.map { if case .mark = $0 { true } else { false } } == true)
        #expect(channel.written.contains(.lease(nil)))
        #expect(machine.views.opened == [view])
        let picture = try #require(machine.views.picture(of: view))
        picture.write(.held(.agentNotUp))
        try await eventually { channel.written.contains(.held(.agentNotUp)) }
        channel.viewerSends(.ack(sequence: 1, dropped: false))
        channel.viewerSends(.keyFrame)
        try await eventually { picture.received == [.ack(sequence: 1, dropped: false), .keyFrame] }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aMachineWithoutADisplayOrAThirdViewIsRefused() async throws {
        var headless = spec
        headless.display = nil
        let (runner, machine, run, _) = try await running(headless)
        await #expect(throws: ServiceError.remoteViewUnavailable(machine: headless.name, reason: .noDisplay)) {
            _ = try await runner.openView(UUID(), viewer: "Studio")
        }
        machine.finish(with: .stopped)
        await run.value

        let (shown, other, again, _) = try await running()
        _ = try await shown.openView(UUID(), viewer: "Studio")
        _ = try await shown.openView(UUID(), viewer: "Air")
        await #expect(throws: ServiceError.remoteViewUnavailable(machine: spec.name, reason: .tooManyViews)) {
            _ = try await shown.openView(UUID(), viewer: "Mini")
        }
        other.finish(with: .stopped)
        await again.value
    }

    // MARK: - Input

    @Test func inputReachesTheMachineInOrderAndIsDoneCumulatively() async throws {
        let (runner, machine, run, _) = try await running()
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        let epoch = try await epoch(of: machine)
        let point = ViewPoint(epoch: epoch, x: 100, y: 200)
        let after = newestMark(channel)

        for (sequence, input) in [
            RemoteInput.move(to: point), .buttonDown(.left, at: point), .buttonUp(.left, at: point),
        ]
        .enumerated() {
            channel.viewerSends(.input(ViewInputItem(sequence: UInt64(sequence + 1), after: after, input: input)))
        }

        try await eventually { done(channel) == 3 }
        let at = DisplayPoint(x: 100, y: 200)
        #expect(machine.viewInput == [.move(to: at), .buttonDown(.left, at: at), .buttonUp(.left, at: at)])
        #expect(machine.viewFrames.allSatisfy { $0?.epoch == epoch })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPointOfAnotherEpochGoesNowhereAndIsStillDone() async throws {
        let (runner, machine, run, _) = try await running()
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        let other = try await epoch(of: machine).next()

        channel.viewerSends(
            .input(
                ViewInputItem(sequence: 1, after: 0, input: .buttonDown(.left, at: ViewPoint(epoch: other, x: 1, y: 1)))
            )
        )

        try await eventually { done(channel) == 1 }
        #expect(machine.viewInput.isEmpty)
        #expect(ended(channel) == nil, "the view stays open")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPointOutsideTheDisplayOrAMarkNotWrittenClosesTheView() async throws {
        let (runner, machine, run, coordinator) = try await running()
        _ = try await runner.openView(UUID(), viewer: "Studio")
        _ = try await runner.openView(UUID(), viewer: "Air")
        let (first, second) = try #require(channels.made.withLock { $0.count == 2 ? ($0[0], $0[1]) : nil })
        let epoch = try await epoch(of: machine)

        first.viewerSends(
            .input(ViewInputItem(sequence: 1, after: 0, input: .move(to: ViewPoint(epoch: epoch, x: 4000, y: 10)))))
        second.viewerSends(.input(ViewInputItem(sequence: 1, after: 1 << 40, input: .keyDown(.a))))

        try await eventually { ended(first) == .malformed && ended(second) == .malformed }
        try await eventually { first.isClosed && second.isClosed }
        try await eventually { coordinator.endedViews.withLock { $0.count } == 2 }
        #expect(machine.viewInput.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func inputPastTheWorkersBoundsEndsTheViewAsAnOverflow() async throws {
        let (runner, machine, run, coordinator) = try await running()
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        machine.holdInput()

        for sequence in 1...(ViewInputQueue.maximumItems + 2) {
            let input: RemoteInput = sequence.isMultiple(of: 2) ? .keyUp(.a) : .keyDown(.a)
            channel.viewerSends(.input(ViewInputItem(sequence: UInt64(sequence), after: 0, input: input)))
        }

        try await eventually { ended(channel) == .inputOverflow }
        try await eventually { coordinator.endedViews.withLock { $0.map(\.1) } == [.inputOverflow] }
        machine.releaseInput()
        machine.finish(with: .stopped)
        await run.value
    }

    // MARK: - The end

    @Test func nothingOfAViewReachesTheMachineAfterItsEndAndWhatOnlyItHeldGoesUp() async throws {
        let (runner, machine, run, coordinator) = try await running()
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        channel.viewerSends(.input(ViewInputItem(sequence: 1, after: 0, input: .keyDown(.shift))))
        try await eventually { done(channel) == 1 }
        machine.holdInput()
        channel.viewerSends(.input(ViewInputItem(sequence: 2, after: 0, input: .keyDown(.b))))
        try await Task.sleep(for: .milliseconds(50))

        channel.viewerCloses()
        try await eventually { coordinator.endedViews.withLock { $0.map(\.1) } == [.closed] }
        machine.releaseInput()

        try await eventually { machine.performed.contains(.keyUp(.shift)) }
        #expect(machine.viewInput == [.keyDown(.shift)], "the second key never went past the gate")
        #expect(await runner.viewCount == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aViewsPressTakesTheMachineFromADrivingAgent() async throws {
        let (runner, machine, run, coordinator) = try await running()
        _ = try await runner.beginControl(ControlState(VirtualMachineRunnerTests.lease))
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        try await eventually {
            channel.written.contains { if case .lease(let control?) = $0 { !control.isPaused } else { false } }
        }

        channel.viewerSends(.input(ViewInputItem(sequence: 1, after: 0, input: .keyDown(.a))))

        try await eventually { coordinator.events.contains(.personTookControl) }
        try await eventually {
            channel.written.contains { if case .lease(let control?) = $0 { control.isPaused } else { false } }
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // MARK: - The agent's pointer

    func agentPointers(_ channel: FakeViewChannel) -> [ViewPoint?] {
        channel.written.compactMap { if case .agentPointer(let point) = $0 { point } else { nil } }
    }

    // No window shows here: the views take the window's cues all the same (ADR-0085, ADR-0174).
    @Test func eachViewShowsTheAgentsPointerWhileTheAgentDrives() async throws {
        let (runner, machine, run, _) = try await running()
        _ = try await runner.beginControl(ControlState(VirtualMachineRunnerTests.lease))
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let first = try #require(channels.made.withLock { $0.first })
        let epoch = try await epoch(of: machine)
        #expect(agentPointers(first).isEmpty, "no pointer before the agent's first action")

        let click = InputAction.click(at: DisplayPoint(x: 100, y: 200), button: .left, count: 1, modifiers: [])
        try await runner.perform([click, click], by: .agent, origin: .agent, frame: nil)
        try await eventually { agentPointers(first) == [ViewPoint(epoch: epoch, x: 100, y: 200)] }

        let drag = InputAction.drag(
            path: [DisplayPoint(x: 10, y: 10), DisplayPoint(x: 300, y: 400)], button: .left, modifiers: [])
        try await runner.perform([drag], by: .agent, origin: .agent, frame: nil)
        let end = ViewPoint(epoch: epoch, x: 300, y: 400)
        try await eventually { agentPointers(first).last == .some(end) }

        _ = try await runner.openView(UUID(), viewer: "Air")
        let second = try #require(channels.made.withLock { $0.dropFirst().first })
        try await eventually { agentPointers(second) == [end] }

        await runner.personTookControl()
        try await eventually { agentPointers(first).last == .some(nil) && agentPointers(second).last == .some(nil) }
        try await runner.perform([.press(Keystroke(.a))], by: .window, origin: .person, frame: nil)
        #expect(agentPointers(first).last == .some(nil))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func theWindowsReportNamesEachOpenViewsDevice() async throws {
        let (runner, machine, run, _) = try await running()
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.viewers == [])
        let studio = UUID()
        _ = try await runner.openView(studio, viewer: "Studio")
        _ = try await runner.openView(UUID(), viewer: "iPhone")
        var shown: [String] = []
        while shown != ["Studio", "iPhone"], let report = await reports.next() {
            shown = report.viewers
        }
        let channel = try #require(channels.made.withLock { $0.first })
        channel.viewerCloses()
        while shown != ["iPhone"], let report = await reports.next() {
            shown = report.viewers
        }
        #expect(shown == ["iPhone"])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aMachineThatStopsEndsItsViews() async throws {
        let (runner, machine, run, coordinator) = try await running()
        let view = UUID()
        _ = try await runner.openView(view, viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })

        machine.finish(with: .stopped)
        await run.value

        try await eventually { ended(channel) == .machineStopped }
        try await eventually { coordinator.endedViews.withLock { $0.first?.0 } == view }
        #expect(machine.views.picture(of: view)?.isEnded == true)
    }

    // MARK: - Output

    @Test func whatTheSocketDoesNotTakeWaitsAndANewerMarkReplacesAnUnwrittenOne() async throws {
        let (runner, machine, run, _) = try await running(room: 0)
        _ = try await runner.openView(UUID(), viewer: "Studio")
        let channel = try #require(channels.made.withLock { $0.first })
        let view = try #require(machine.views.opened.first)
        let picture = try #require(machine.views.picture(of: view))
        try await Task.sleep(for: .milliseconds(600))
        picture.write(.held(.locked))
        #expect(channel.writtenBytes == 0)

        channel.makeRoom()

        try await eventually { channel.written.contains(.held(.locked)) }
        let marks = channel.written.filter { if case .mark = $0 { true } else { false } }
        #expect(marks.count <= 2, "marks made while the socket was full replace one another")
        machine.finish(with: .stopped)
        await run.value
    }
}

// The view sockets the runner made, in order.
final class MadeChannels: Sendable {
    let made = Mutex<[FakeViewChannel]>([])
}
