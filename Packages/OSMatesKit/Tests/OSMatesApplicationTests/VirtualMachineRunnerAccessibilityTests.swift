import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The worker's accessibility requests: its epoch, the display the boxes are pixels of, and actions that wait for the
// input queued before them without holding the input turn (ADR-0058). A Wayland desktop's tree has no display of
// its own and takes the one shown (ADR-0146).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerAccessibilityTests {
    let display = VirtualMachineRunnerDisplayTests()

    static let tree = AccessibilityTree(
        displayWidth: 1920, displayHeight: 1200, scope: .focused,
        elements: [
            AccessibilityElement(
                ref: "kqzxw1", depth: 0, role: .window, native: "Window", name: "Untitled - Notepad",
                box: ElementBox(x: 0, y: 0, width: 800, height: 600), app: "Notepad.exe"),
            AccessibilityElement(
                ref: "kqzxw2", depth: 1, role: .document, native: "Document", name: "Text editor", value: "secret text",
                box: ElementBox(x: 10, y: 50, width: 780, height: 540), actions: [.setValue, .focus]),
        ], walked: 3)

    func running(clock: ManualClock? = nil) async throws
        -> (VirtualMachineRunner, FakeWorkerCoordinator, Task<Void, Never>, FakeMachine)
    {
        let (runner, coordinator, run) = try await display.running(
            prepare: { guest in guest.accessibilityTree = Self.tree }, clock: clock ?? SuspendingClock())
        if let clock {
            let machine = try display.machine
            try await drive(clock) { await display.isSettled(coordinator, machine) }
        } else {
            try await display.settled(coordinator)
        }
        return (runner, coordinator, run, try display.machine)
    }

    func read(_ runner: VirtualMachineRunner, timeout: Duration = .seconds(5)) async throws -> AccessibilityTree {
        guard let tree = try await read(runner, .tree(.init(timeout: timeout), mode: .full)).tree else {
            throw ServiceError.controlFailed("no tree")
        }
        return tree
    }

    func read(_ runner: VirtualMachineRunner, _ request: AccessibilityReadRequest) async throws -> AccessibilityRead {
        guard case .accessibilityTree(let read) = try await runner.guest(.accessibilityTree(request)) else {
            throw ServiceError.controlFailed("no read")
        }
        return read
    }

    func act(_ runner: VirtualMachineRunner, _ ref: String) async throws -> ElementActionResult {
        guard case .elementAction(let result) = try await runner.guest(.elementAction(.init(ref: ref, kind: .invoke)))
        else { throw ServiceError.controlFailed("no result") }
        return result
    }

    @Test func requestsCarryTheEpochOfTheConnection() async throws {
        let (runner, _, run, machine) = try await running()

        let tree = try await read(runner)
        _ = try await act(runner, "kqzxw2")

        #expect(tree == Self.tree)
        let first = try #require(machine.guest.treeRequests.first?.epoch)
        #expect(machine.guest.acts.first?.epoch == first)

        // A new connection to the agent renews it, so the guest answers that the older ref is stale.
        machine.guest.disconnect()
        try await eventually { machine.guest.isConnected }
        await #expect(throws: ServiceError.staleElement(ref: "kqzxw2", reason: FakeGuestAgent.staleReason)) {
            try await act(runner, "kqzxw2")
        }
        let second = try #require(machine.guest.acts.last?.epoch)
        #expect(second != first)
        _ = try await read(runner)
        #expect(machine.guest.treeRequests.last?.epoch == second)
        _ = try await act(runner, "kqzxw2")
        try await display.stop(run)
    }

    @Test func readsAgainWhenTheDisplayChangedSize() async throws {
        let (runner, _, run, machine) = try await running()
        machine.guest.accessibilityDisplays = [(1600, 1000), (1920, 1200)]

        let tree = try await read(runner)

        #expect(tree.displayWidth == 1920 && machine.guest.treeRequests.count == 2)
        let left = try #require(machine.guest.treeRequests.last?.request.timeout)
        #expect(left < .seconds(5) && left >= .milliseconds(500), "the time left")

        machine.guest.accessibilityDisplays = [(1600, 1000)]
        await #expect(throws: ServiceError.displayChangedSize) {
            try await read(runner)
        }
        #expect(machine.guest.treeRequests.count == 4)
        try await display.stop(run)
    }

    @Test func aWaylandTreeReadsAtTheShownSize() async throws {
        let (runner, _, run, machine) = try await running()
        machine.guest.accessibilityWithoutPositions = true
        let shown = try await machine.displayState()

        let tree = try await read(runner)

        #expect(tree.displayWidth == shown.width && tree.displayHeight == shown.height)
        #expect(tree.elements.allSatisfy { $0.box == nil })
        #expect(machine.guest.treeRequests.count == 1, "the size shown before the read is the one compared after")
        try await display.stop(run)
    }

    // A machine without a display reads through its agent: a Linux guest without a desktop says why it has no tree,
    // and a tree with a screen of its own keeps that size.
    @Test func aMachineWithoutADisplayAsksItsAgent() async throws {
        var spec = VirtualMachineRunnerDisplayTests.spec(system: .linux)
        spec.display = nil
        let (runner, coordinator, run) = try await display.running(
            spec, prepare: { guest in guest.accessibilityTree = Self.tree })
        try await display.agentConnected(coordinator)
        let machine = try display.machine

        #expect(try await read(runner) == Self.tree)

        machine.guest.accessibilityWithoutPositions = true
        await #expect(throws: ServiceError.elementsWithoutAScreen) { try await read(runner) }

        let noDesktop = ServiceError.guestFeatureUnavailable(
            "a Linux guest without a desktop has no accessibility tree")
        machine.guest.accessibilityRefusal = noDesktop
        await #expect(throws: noDesktop) { try await read(runner) }
        try await display.stop(run)
    }

    @Test func doesNotReadAgainWithoutTimeLeft() async throws {
        let (runner, _, run, machine) = try await running()
        machine.guest.accessibilityDisplays = [(1600, 1000)]
        let asked = machine.guest.treeRequests.count

        await #expect(throws: ServiceError.displayChangedSize) {
            try await read(runner, timeout: .milliseconds(500))
        }
        #expect(machine.guest.treeRequests.count == asked + 1)
        try await display.stop(run)
    }

    @Test func anActWaitsForInputAlreadyQueued() async throws {
        let (runner, _, run, machine) = try await running()
        _ = try await read(runner)
        machine.holdInput()
        let typing = Task { try await runner.perform([.type("abc")], by: .agent) }
        try await eventually { machine.performed.contains(.type("abc")) }

        let acting = Task { try await act(runner, "kqzxw2") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.acts.isEmpty, "the act waits for the input turn")

        machine.releaseInput()
        try await typing.value
        _ = try await acting.value
        #expect(machine.guest.acts.count == 1)
        try await display.stop(run)
    }

    @Test func inputGoesOnWhileAnActWaitsForTheGuest() async throws {
        let (runner, _, run, machine) = try await running()
        _ = try await read(runner)
        machine.guest.holdsActs = true

        let acting = Task { try await act(runner, "kqzxw2") }
        try await eventually { machine.guest.heldActs == 1 }
        machine.windowInput(.press(Keystroke(.a)))
        try await runner.perform([.type("xy")], by: .agent)
        try await eventually { machine.performed.contains(.press(Keystroke(.a))) }

        #expect(machine.guest.heldActs == 1)
        machine.guest.holdsActs = false
        _ = try await acting.value
        try await display.stop(run)
    }

    @Test func logsCountsAndTimesButNoValue() async throws {
        let (runner, _, run, _) = try await running()

        _ = try await read(runner)
        _ = try await act(runner, "kqzxw2")

        let lines = display.log.lines.withLock { $0 }.filter { $0.hasPrefix("Accessibility") }
        #expect(lines.count == 2, "\(lines)")
        #expect(lines.first?.contains("2 listed of 3 walked") == true, "\(lines)")
        #expect(lines.last?.contains("invoke on kqzxw2") == true, "\(lines)")
        #expect(!lines.contains { $0.contains("secret text") })
        try await display.stop(run)
    }

    @Test func aPausedMachineRefusesBoth() async throws {
        let (runner, _, run, machine) = try await running()
        machine.emit(.paused(.volumeFull(path: "/")))
        try await eventually { await runner.pauseReason != nil }

        for request in [
            GuestRequest.accessibilityTree(.tree(.init(), mode: .full)),
            .elementAction(.init(ref: "kqzxw2", kind: .invoke)),
        ] {
            await #expect(throws: ServiceError.self) { try await runner.guest(request) }
        }
        #expect(machine.guest.treeRequests.isEmpty && machine.guest.acts.isEmpty)
        try await display.stop(run)
    }

    // A pause while an act waits for the input turn refuses it once the input is through.
    @Test func aPauseDuringTheInputTurnRefusesTheAct() async throws {
        let (runner, _, run, machine) = try await running()
        machine.holdInput()
        let typing = Task { try await runner.perform([.type("abc")], by: .agent) }
        try await eventually { machine.performed.contains(.type("abc")) }
        let acting = Task { try await act(runner, "kqzxw2") }
        try await Task.sleep(for: .milliseconds(100))

        machine.emit(.paused(.volumeFull(path: "/")))
        try await eventually { await runner.pauseReason != nil }
        machine.releaseInput()

        _ = try? await typing.value
        await #expect(throws: ServiceError.self) { try await acting.value }
        #expect(machine.guest.acts.isEmpty)
        try await display.stop(run)
    }

    // MARK: - Reads in a mode and changes (ADR-0142)

    @Test func aSkeletonAsksTheGuestOneLevelMore() async throws {
        let (runner, _, run, machine) = try await running()

        let read = try await read(runner, .tree(AccessibilityTreeRequest(maximumDepth: 3), mode: .skeleton))

        #expect(machine.guest.treeRequests.last?.request.maximumDepth == 4)
        #expect(read.mode == .skeleton && read.tree?.elements.map(\.children) == [1, 0])
        try await display.stop(run)
    }

    @Test func changesReadAgainWithTheBasesRequest() async throws {
        let (runner, _, run, machine) = try await running()
        let asked = AccessibilityTreeRequest(scope: .screen, maximumDepth: 7, maximumElements: 900)
        let first = try await read(runner, .tree(asked, mode: .interactive))
        var tree = Self.tree
        tree.elements[1].value = "other text"
        machine.guest.accessibilityTree = tree

        let read = try await read(runner, .changes(since: first.id, timeout: .seconds(3)))

        var expected = asked
        expected.timeout = .seconds(3)
        #expect(machine.guest.treeRequests.last?.request == expected)
        let changes = try #require(read.changes)
        #expect(read.mode == .interactive && changes.since == first.id && read.id != first.id)
        #expect(changes.entries.map(\.element.ref) == ["kqzxw2"] && changes.entries.first?.fields == [.value])
        let lines = display.log.lines.withLock { $0 }.filter { $0.hasPrefix("Accessibility tree") }
        #expect(lines.last?.contains("since \(first.id)") == true, "\(lines)")
        #expect(!lines.contains { $0.contains("other text") })
        try await display.stop(run)
    }

    @Test func aNewConnectionDropsTheReads() async throws {
        let (runner, _, run, machine) = try await running()
        let first = try await read(runner, .tree(.init(), mode: .full))

        machine.guest.disconnect()
        try await eventually { machine.guest.isConnected }

        await #expect(throws: ServiceError.noSuchElementRead(first.id)) {
            try await read(runner, .changes(since: first.id, timeout: .seconds(5)))
        }
        try await display.stop(run)
    }

    @Test func anActKeepsTheReadsAsTheGuestsRefs() async throws {
        let clock = ManualClock()
        let (runner, _, run, _) = try await running(clock: clock)
        let first = try await read(runner, .tree(.init(), mode: .full))
        clock.advance(by: .seconds(540))
        _ = try await act(runner, "kqzxw2")
        clock.advance(by: .seconds(120))

        let again = try await read(runner, .changes(since: first.id, timeout: .seconds(5)))

        #expect(again.changes?.unchanged == 2)
        // 10 minutes with no element request.
        clock.advance(by: .seconds(600))
        await #expect(throws: ServiceError.noSuchElementRead(again.id)) {
            try await read(runner, .changes(since: again.id, timeout: .seconds(5)))
        }
        try await display.stop(run)
    }

    @Test func aResizeDuringAChangesReadReadsOnceMore() async throws {
        let (runner, _, run, machine) = try await running()
        let first = try await read(runner, .tree(.init(), mode: .full))
        let asked = machine.guest.treeRequests.count
        machine.guest.accessibilityDisplays = [(1600, 1000), (1920, 1200)]

        let read = try await read(runner, .changes(since: first.id, timeout: .seconds(5)))

        #expect(machine.guest.treeRequests.count == asked + 2)
        #expect(read.changes?.unchanged == 2 && read.changes?.entries.isEmpty == true)
        try await display.stop(run)
    }

    static let withText = AccessibilityTree(
        displayWidth: 1920, displayHeight: 1200, scope: .focused,
        elements: tree.elements + [
            AccessibilityElement(
                ref: "kqzxw3", depth: 1, role: .text, native: "Text", name: "Status",
                box: ElementBox(x: 10, y: 1100, width: 300, height: 40), actions: [.scrollIntoView])
        ], walked: 4)

    @Test func pointerBoxesComeFromTheWholeListing() async throws {
        let (runner, run, machine, presenter) = try await watched()
        machine.guest.accessibilityTree = Self.withText
        let read = try await read(runner, .tree(.init(), mode: .interactive))
        #expect(read.tree?.elements.map(\.ref) == ["kqzxw1", "kqzxw2"], "the text takes no operating action")

        _ = try await act(runner, "kqzxw3")

        #expect(presenter.approached.first?.kind == .element(ElementBox(x: 10, y: 1100, width: 300, height: 40)))
        try await display.stop(run)
    }

    @Test func pointerBoxesKeepTheRefsAChangesReadDidNotList() async throws {
        let (runner, run, machine, presenter) = try await watched()
        let first = try await read(runner, .tree(.init(), mode: .full))
        var moved = Self.tree
        moved.elements[0].ref = "mmmmm1"
        moved.elements[1].ref = "mmmmm2"
        moved.elements[1].box = ElementBox(x: 20, y: 60, width: 780, height: 500)
        machine.guest.accessibilityTree = moved
        let changes = try #require(try await read(runner, .changes(since: first.id, timeout: .seconds(5))).changes)
        #expect(changes.entries.map(\.element.ref) == ["mmmmm2"] && changes.unchanged == 1)

        _ = try await act(runner, "kqzxw1")
        _ = try await act(runner, "kqzxw2")

        #expect(
            presenter.approached.map(\.kind) == [
                .element(ElementBox(x: 0, y: 0, width: 800, height: 600)),
                .element(ElementBox(x: 20, y: 60, width: 780, height: 500)),
            ], "the window by the ref it kept, the document by its earlier ref at its new box")
        try await display.stop(run)
    }
}
