import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The worker's accessibility requests: its epoch, the display the boxes are pixels of, and actions that wait for the
// input queued before them without holding the input turn (ADR-0058).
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

    func running() async throws -> (VirtualMachineRunner, FakeWorkerCoordinator, Task<Void, Never>, FakeMachine) {
        let (runner, coordinator, run) = try await display.running { guest in
            guest.accessibilityTree = Self.tree
        }
        try await display.settled(coordinator)
        return (runner, coordinator, run, try display.machine)
    }

    func read(_ runner: VirtualMachineRunner, timeout: Duration = .seconds(5)) async throws -> AccessibilityTree {
        guard case .accessibilityTree(let tree) = try await runner.guest(.accessibilityTree(.init(timeout: timeout)))
        else { throw ServiceError.controlFailed("no tree") }
        return tree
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
        try await display.eventually { machine.guest.isConnected }
        await #expect(throws: ServiceError.staleElement(ref: "kqzxw2", reason: FakeGuestAgent.staleReason)) {
            try await act(runner, "kqzxw2")
        }
        let second = try #require(machine.guest.acts.last?.epoch)
        #expect(second != first)
        _ = try await read(runner)
        #expect(machine.guest.treeRequests.last?.epoch == second)
        _ = try await act(runner, "kqzxw2")
        await display.stop(run)
    }

    @Test func readsAgainWhenTheDisplayChangedSize() async throws {
        let (runner, _, run, machine) = try await running()
        machine.guest.accessibilityDisplays = [(1600, 1000), (1920, 1200)]

        let tree = try await read(runner)

        #expect(tree.displayWidth == 1920 && machine.guest.treeRequests.count == 2)
        let left = try #require(machine.guest.treeRequests.last?.request.timeout)
        #expect(left < .seconds(5) && left >= .milliseconds(500), "the time left")

        machine.guest.accessibilityDisplays = [(1600, 1000)]
        await #expect(throws: ServiceError.controlFailed(VirtualMachineRunner.displayChangedSize)) {
            try await read(runner)
        }
        #expect(machine.guest.treeRequests.count == 4)
        await display.stop(run)
    }

    @Test func doesNotReadAgainWithoutTimeLeft() async throws {
        let (runner, _, run, machine) = try await running()
        machine.guest.accessibilityDisplays = [(1600, 1000)]
        let asked = machine.guest.treeRequests.count

        await #expect(throws: ServiceError.controlFailed(VirtualMachineRunner.displayChangedSize)) {
            try await read(runner, timeout: .milliseconds(500))
        }
        #expect(machine.guest.treeRequests.count == asked + 1)
        await display.stop(run)
    }

    @Test func anActWaitsForInputAlreadyQueued() async throws {
        let (runner, _, run, machine) = try await running()
        _ = try await read(runner)
        machine.holdInput()
        let typing = Task { try await runner.perform([.type("abc")], by: .agent) }
        try await display.eventually { machine.performed.contains(.type("abc")) }

        let acting = Task { try await act(runner, "kqzxw2") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.acts.isEmpty, "the act waits for the input turn")

        machine.releaseInput()
        try await typing.value
        _ = try await acting.value
        #expect(machine.guest.acts.count == 1)
        await display.stop(run)
    }

    @Test func inputGoesOnWhileAnActWaitsForTheGuest() async throws {
        let (runner, _, run, machine) = try await running()
        _ = try await read(runner)
        machine.guest.holdsActs = true

        let acting = Task { try await act(runner, "kqzxw2") }
        try await display.eventually { machine.guest.heldActs == 1 }
        machine.windowInput(.press(Keystroke(.a)))
        try await runner.perform([.type("xy")], by: .agent)
        try await display.eventually { machine.performed.contains(.press(Keystroke(.a))) }

        #expect(machine.guest.heldActs == 1)
        machine.guest.holdsActs = false
        _ = try await acting.value
        await display.stop(run)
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
        await display.stop(run)
    }

    @Test func aPausedMachineRefusesBoth() async throws {
        let (runner, _, run, machine) = try await running()
        machine.emit(.paused(.volumeFull(path: "/")))
        try await display.eventually { await runner.pauseReason != nil }

        for request in [GuestRequest.accessibilityTree(.init()), .elementAction(.init(ref: "kqzxw2", kind: .invoke))] {
            await #expect(throws: ServiceError.self) { try await runner.guest(request) }
        }
        #expect(machine.guest.treeRequests.isEmpty && machine.guest.acts.isEmpty)
        await display.stop(run)
    }

    // A pause while an act waits for the input turn refuses it once the input is through.
    @Test func aPauseDuringTheInputTurnRefusesTheAct() async throws {
        let (runner, _, run, machine) = try await running()
        machine.holdInput()
        let typing = Task { try await runner.perform([.type("abc")], by: .agent) }
        try await display.eventually { machine.performed.contains(.type("abc")) }
        let acting = Task { try await act(runner, "kqzxw2") }
        try await Task.sleep(for: .milliseconds(100))

        machine.emit(.paused(.volumeFull(path: "/")))
        try await display.eventually { await runner.pauseReason != nil }
        machine.releaseInput()

        _ = try? await typing.value
        await #expect(throws: ServiceError.self) { try await acting.value }
        #expect(machine.guest.acts.isEmpty)
        await display.stop(run)
    }
}
