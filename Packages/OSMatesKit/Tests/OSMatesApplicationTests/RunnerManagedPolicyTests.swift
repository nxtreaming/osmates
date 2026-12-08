import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0195: the worker reads the organization's keys at each drag and drop of its window, so a profile that arrives
// while the machine runs stops the next one.
extension VirtualMachineRunnerTests {
    @Test(.timeLimit(.minutes(1))) func dragAndDropOffRefusesDropsAndDragsByItsKey() async throws {
        let source = FakeManagedPolicySource()
        let files = FakeHostFileSystem()
        files.addFolder("/Users/me/work/folder")
        let (runner, machine, run, _) = try await shareMachine(
            shares: [Self.work], files: files, policy: .over(source))
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.dragged = [GuestDraggedFile(path: "C:\\report.pdf", isFolder: false, count: 1, bytes: 3)]
        _ = try await runner.drop(["/Users/me/work/folder/"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        #expect(machine.guest.drops.count == 1, "absent, the key changes nothing")

        let policy = ManagedPolicy(dragAndDrop: false)
        source.set(policy)

        await #expect(throws: ServiceError.managed(.allowDragAndDrop, policy)) {
            _ = try await runner.drop(["/Users/me/work/folder/"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        }
        await #expect(throws: ServiceError.managed(.allowDragAndDrop, policy)) {
            _ = try await runner.dragOut(at: DisplayPoint(x: 1, y: 1))
        }
        await #expect(throws: ServiceError.managed(.allowDragAndDrop, policy)) {
            try await runner.copyDragged(machine.guest.dragged[0], to: "/Users/me/Desktop/report.pdf") { _ in }
        }
        #expect(machine.guest.drops.count == 1)
        #expect(machine.guest.takes.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // ADR-0243: the machine's own switch, which an isolation turns off, applies at once: a drop is refused with why,
    // and a drag out of the window carries nothing.
    @Test(.timeLimit(.minutes(1))) func theMachinesSwitchRefusesDropsAndCarriesNothingOut() async throws {
        let files = FakeHostFileSystem()
        files.addFolder("/Users/me/work/folder")
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.dragged = [GuestDraggedFile(path: "C:\\report.pdf", isFolder: false, count: 1, bytes: 3)]

        try await runner.apply(.dragAndDrop(false))

        await #expect {
            _ = try await runner.drop(["/Users/me/work/folder/"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        } throws: { error in
            guard case ServiceError.invalidInput(let reason) = error else { return false }
            return reason.hasPrefix("Drag and drop is off for ")
        }
        #expect(try await runner.dragOut(at: DisplayPoint(x: 1, y: 1)).isEmpty)
        await #expect(throws: ServiceError.self) {
            try await runner.copyDragged(machine.guest.dragged[0], to: "/Users/me/Desktop/report.pdf") { _ in }
        }
        #expect(machine.guest.drops.isEmpty && machine.guest.takes.isEmpty)

        try await runner.apply(.dragAndDrop(true))
        _ = try await runner.drop(["/Users/me/work/folder/"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        #expect(machine.guest.drops.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }
}
