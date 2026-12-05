import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// While an agent drives, its pointer goes to the box of the element the guest listed before the action; a takeover
// meanwhile stops the call before its request (ADR-0085).
extension VirtualMachineRunnerAccessibilityTests {
    func watched() async throws -> (VirtualMachineRunner, Task<Void, Never>, FakeMachine, FakeAgentPointerPresenter) {
        let (runner, _, run, machine) = try await running()
        _ = try await runner.beginControl(ControlState(VirtualMachineRunnerTests.lease))
        let presenter = FakeAgentPointerPresenter()
        await runner.show(agentPointer: presenter)
        return (runner, run, machine, presenter)
    }

    @Test func anActOnAListedElementShowsItsBoxFirst() async throws {
        let (runner, run, _, presenter) = try await watched()
        _ = try await read(runner)

        _ = try await act(runner, "kqzxw2")

        let cue = try #require(presenter.approached.first)
        #expect(cue.kind == .element(ElementBox(x: 10, y: 50, width: 780, height: 540)))
        #expect(cue.point == DisplayPoint(x: 400, y: 320) && cue.width == 1920 && cue.height == 1200)
        try await display.stop(run)
    }

    @Test func aTakeoverDuringTheElementsApproachStopsTheCallBeforeItsRequest() async throws {
        let (runner, run, machine, presenter) = try await watched()
        _ = try await read(runner)
        presenter.holdApproaches()
        let action = Task { try await act(runner, "kqzxw2") }
        try await eventually { presenter.approached.count == 1 }

        await runner.personUsedWindow()

        await #expect(throws: ServiceError.self) { try await action.value }
        #expect(machine.guest.acts.isEmpty)
        try await display.stop(run)
    }

    @Test func anUnknownRefOrNoAgentShowsNothing() async throws {
        let (runner, run, _, presenter) = try await watched()

        _ = try? await act(runner, "kqzxw2")
        _ = try await read(runner)
        _ = try? await act(runner, "zzzzz9")
        try await runner.showControl(nil)
        _ = try await act(runner, "kqzxw2")

        #expect(presenter.approached.isEmpty)
        try await display.stop(run)
    }
}
