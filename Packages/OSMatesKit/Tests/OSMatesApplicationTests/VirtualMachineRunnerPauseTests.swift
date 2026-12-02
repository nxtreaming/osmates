import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What the clipboard, the shares and the window's drops and input do while the machine holds its guest (ADR-0046).
extension VirtualMachineRunnerTests {
    static let pausedChannel = ClipboardChannel.unavailable("the machine is paused: \(fullVolume)")

    @Test(.timeLimit(.minutes(1))) func refusesThePersonsPasteWhilePaused() async throws {
        let (runner, machine, run, _) = try await clipboardMachine()
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { await runner.clipboardStatus().channel == Self.pausedChannel }

        await runner.paste(PastedContent(content: ClipboardContent(text: "a"), isConcealed: false, changeCount: 3))

        #expect(machine.guest.clipboardSets.isEmpty && machine.performed.isEmpty)
        machine.emit(.resumed)
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        await runner.paste(PastedContent(content: ClipboardContent(text: "b"), isConcealed: false, changeCount: 4))
        #expect(machine.guest.clipboardSets.map(\.content.text) == ["b"])
        machine.finish(with: .stopped)
        await run.value
    }

    // The watch in flight ends, and none starts until the guest runs again.
    @Test(.timeLimit(.minutes(1))) func stopsWatchingTheGuestsClipboardWhilePaused() async throws {
        let pasteboard = FakeHostPasteboard()
        let (runner, machine, run, _) = try await clipboardMachine(sharing: .toMac, pasteboard: pasteboard)
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        await runner.windowBecameKey()
        try await eventually { machine.guest.clipboardWatches > 0 }

        machine.emit(.paused(Self.volumeFull))
        try await eventually { await runner.clipboardStatus().channel == Self.pausedChannel }
        let watches = machine.guest.clipboardWatches
        try await Task.sleep(for: .milliseconds(100))

        #expect(machine.guest.clipboardWatches == watches)
        machine.emit(.resumed)
        try await eventually { machine.guest.clipboardWatches > watches }
        machine.guest.copyInGuest(ClipboardContent(text: "after"))
        try await eventually { pasteboard.writes.count == 1 }
        machine.finish(with: .stopped)
        await run.value
    }

    // As files and commands are. A process the guest already runs is asked about once the guest runs again: until
    // then the request says that the machine is paused, and its follower asks again (ADR-0071).
    @Test(.timeLimit(.minutes(1))) func refusesTheGuestsClipboardRequestsWhilePaused() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(answerWait: .milliseconds(200))
        try await agentServes(runner)
        machine.guest.endless = ["cat"]
        let process = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["cat"]), id: process, again: false))
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        let paused = ServiceError.machinePaused(spec.id, Self.fullVolume, reason: Self.volumeFull)

        await #expect(throws: paused) { try await runner.guest(.clipboardState) }
        await #expect(throws: paused) {
            try await runner.guest(.readClipboard(part: .text, sequence: 1, offset: 0, length: 16))
        }
        await #expect(throws: paused) {
            try await runner.guest(.stageClipboard(stage: 1, offset: 0, total: 2, data: Data("ok".utf8)))
        }
        await #expect(throws: paused) { try await runner.guest(.setClipboard(ClipboardSet(stage: 1))) }
        await #expect(throws: paused) { try await runner.guest(.info) }
        await #expect {
            try await runner.guest(.waitForProcess(process: process, wait: .zero))
        } throws: { error in
            guard case .guestAgentSilent(let silence) = error as? ServiceError else { return false }
            return silence.held == Self.fullVolume
        }
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        try await agentServes(runner)
        guard case .processState(let state) = try await runner.guest(.waitForProcess(process: process, wait: .zero))
        else { throw ServiceError.controlFailed("no state") }
        #expect(state.isRunning)
        machine.finish(with: .stopped)
        await run.value
    }

    // Neither needs the guest: the worker changes its file server and its clipboard, and the guest sees the shares
    // once it runs.
    @Test(.timeLimit(.minutes(1))) func appliesSettingChangesWhilePaused() async throws {
        let (runner, machine, run, coordinator) = try await shareMachine(shares: [Self.work])
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        try await runner.apply(.share(Self.docs))
        try await runner.apply(.clipboard(.off))

        #expect(machine.shareChanges.last == [Self.work, Self.docs])
        #expect(await runner.shares().map(\.share) == [Self.work, Self.docs])
        #expect(await runner.clipboardStatus() == ClipboardStatus(sharing: .off, channel: .off))
        machine.finish(with: .stopped)
        await run.value
    }

    // The window shows the refusal in its own alert. A drag off the window takes no files and shows nothing, since
    // the guest took no part in it.
    @Test(.timeLimit(.minutes(1))) func refusesDropsAndDragsWhilePaused() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/me/a.txt"] = Data("a".utf8)
        let (runner, machine, run, coordinator) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        let paused = ServiceError.machinePaused(spec.id, Self.fullVolume, reason: Self.volumeFull)
        let report = GuestDraggedFile(path: "C:\\report.pdf", isFolder: false, count: 1, bytes: 3)
        machine.guest.dragged = [report]

        await #expect(throws: paused) {
            _ = try await runner.drop(["/Users/me/a.txt"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        }
        #expect(try await runner.dragOut(at: DisplayPoint(x: 799, y: 300)).isEmpty)
        await #expect(throws: paused) { try await runner.copyDragged(report, to: "/Users/me/report.pdf") { _ in } }
        #expect(machine.guest.drops.isEmpty && machine.guest.takes.isEmpty && machine.performed.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A paste, a drop and an input queued behind another caller's turn find the pause once they get it.
    @Test(.timeLimit(.minutes(1))) func refusesInputThatWaitedForItsTurnThroughAPause() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/me/a.txt"] = Data("a".utf8)
        let (runner, machine, run, _) = try await clipboardMachine(files: files)
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        let (taken, take) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let holding = Task {
            await runner.withInputTurn {
                take.finish()
                for await _ in released {}
            }
        }
        for await _ in taken {}
        let drop = Task { try await runner.drop(["/Users/me/a.txt"], at: DisplayPoint(x: 1, y: 1)) { _ in } }
        let paste = Task {
            await runner.paste(PastedContent(content: ClipboardContent(text: "a"), isConcealed: false, changeCount: 3))
        }
        let input = Task { try await runner.perform([.paste("b")], by: .agent) }
        try await Task.sleep(for: .milliseconds(100))
        machine.emit(.paused(Self.volumeFull))
        try await eventually { await runner.clipboardStatus().channel == Self.pausedChannel }

        release.finish()
        await holding.value

        let paused = ServiceError.machinePaused(spec.id, Self.fullVolume, reason: Self.volumeFull)
        await #expect(throws: paused) { try await drop.value }
        await #expect(throws: paused) { try await input.value }
        await paste.value
        #expect(machine.guest.drops.isEmpty && machine.guest.clipboardSets.isEmpty && machine.performed.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // The agent already had it: it lands once the guest runs, and the pointer goes to its point.
    @Test(.timeLimit(.minutes(1))) func finishesADropTheGuestTookBeforeThePause() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/me/work/a.txt"] = Data("a".utf8)
        let (runner, machine, run, coordinator) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.holdsDrops = true
        let point = DisplayPoint(x: 100, y: 200)
        let drop = Task { try await runner.drop(["/Users/me/work/a.txt"], at: point) { _ in } }
        try await eventually { machine.guest.heldDrops == 1 }

        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        machine.guest.holdsDrops = false

        #expect(try await drop.value == .copy)
        #expect(machine.guest.drops.map(\.paths) == [["Z:\\work\\a.txt"]])
        #expect(machine.performed.last == .move(to: point))
        machine.finish(with: .stopped)
        await run.value
    }

    // Quietly; what the person lets go still goes, so that nothing stays pressed once the guest runs, and where the
    // pointer was before the pause, so that a drag in the guest does not drop elsewhere.
    @Test(.timeLimit(.minutes(1))) func dropsTheWindowsInputWhilePaused() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (_, machine, run, coordinator) = try await runningMachine(spec)
        let point = DisplayPoint(x: 10, y: 10)
        machine.windowInput(.buttonDown(.left, at: point))
        machine.windowInput(.keyDown(.a))
        try await eventually { machine.performed == [.buttonDown(.left, at: point), .keyDown(.a)] }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        machine.windowInput(.move(to: DisplayPoint(x: 20, y: 20)))
        machine.windowInput(.keyDown(.b))
        machine.windowInput(.keyUp(.a))
        machine.windowInput(.buttonUp(.left, at: DisplayPoint(x: 30, y: 30)))
        machine.windowInput(.scroll(at: point, deltaX: 0, deltaY: -1, modifiers: []))

        try await eventually { machine.performed.count == 4 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(
            machine.performed == [
                .buttonDown(.left, at: point), .keyDown(.a), .keyUp(.a), .buttonUp(.left, at: point),
            ])
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        machine.windowInput(.keyDown(.c))
        try await eventually { machine.performed.last == .keyDown(.c) }
        machine.finish(with: .stopped)
        await run.value
    }
}
