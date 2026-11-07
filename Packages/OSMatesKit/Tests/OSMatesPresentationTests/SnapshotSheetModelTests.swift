import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// The machine window's Take Snapshot sheet: memory as the engine has it, the machine as it changes, a taken name and the
// take (ADR-0048, ADR-0079).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SnapshotSheetModelTests {
    static let library = MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false))

    static func condition(_ report: MachineReport) -> MachineCondition {
        MachineCondition(report, traits: library)
    }

    // A stopped machine's snapshot saves its disks; memory starts on where the machine has it.
    @Test func readsTheEnginesMemory() {
        let stopped = SnapshotSheetModel(condition: Self.condition(MachineReport(state: .stopped))) { _, _ in }
        #expect(!stopped.includesMemory && !stopped.savesMemory && stopped.canTake)
        let running = SnapshotSheetModel(condition: Self.condition(MachineReport(state: .running))) { _, _ in }
        #expect(running.includesMemory && running.savesMemory)
    }

    // B-D26: memory goes when the machine no longer has it, and a machine that cannot be saved now waits.
    @Test func followsTheMachine() {
        let sheet = SnapshotSheetModel(condition: Self.condition(MachineReport(state: .running))) { _, _ in }
        #expect(sheet.savesMemory)
        sheet.condition = Self.condition(MachineReport(state: .stopped))
        #expect(!sheet.savesMemory && sheet.canTake)
        sheet.condition = Self.condition(MachineReport(state: .stopping))
        #expect(!sheet.canTake)
    }

    @Test func aTakenNameWaitsForAnother() async {
        let sheet = SnapshotSheetModel(
            condition: Self.condition(MachineReport(state: .running)), take: { _, _ in },
            names: { ["before update"] })
        await sheet.readTakenNames()
        sheet.name = " before update "
        #expect(sheet.isNameTaken && !sheet.canTake)
        sheet.name = "after update"
        #expect(sheet.canTake)
    }

    // The take as osmatesd answers it: held until released, then failing or recording what it took.
    @MainActor
    final class Taker {
        var taken: [(String?, Bool)] = []
        var release: CheckedContinuation<Void, Never>?
        var failure: (any Error)?

        func take(_ name: String?, _ memory: Bool) async throws {
            await withCheckedContinuation { release = $0 }
            if let failure { throw failure }
            taken.append((name, memory))
        }

        func untilHeld() async throws {
            for _ in 0..<200 where release == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func answer() {
            release?.resume()
            release = nil
        }
    }

    // B-D25: the take passes the trimmed name and the memory; the sheet cannot go while it takes, and takes again after
    // a failure.
    @Test func takesOnceWithTheNameAndMemory() async throws {
        let taker = Taker()
        let sheet = SnapshotSheetModel(
            condition: Self.condition(MachineReport(state: .paused, pauseReason: .person)), take: taker.take)
        sheet.name = "  paused  "
        sheet.includesMemory = false

        let first = Task { try await sheet.take() }
        try await taker.untilHeld()
        #expect(sheet.isTaking && !sheet.canTake && !sheet.canCancel)
        #expect(try await sheet.take() == false, "a second take does nothing while the first runs")
        taker.answer()
        #expect(try await first.value)
        #expect(taker.taken.map(\.0) == ["paused"] && taker.taken.map(\.1) == [false])
        #expect(!sheet.isTaking && sheet.canCancel)

        taker.failure = ServiceError.invalidInput("No room for the snapshot.")
        let second = Task { try await sheet.take() }
        try await taker.untilHeld()
        taker.answer()
        await #expect(throws: ServiceError.self) { try await second.value }
        #expect(!sheet.isTaking && sheet.canTake)
    }
}
