import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Part 3's shared views in light and dark, which `make screenshots` writes for the pull request.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SharedViewsScreenshots {
    let screenshots = Screenshots()
    static let gib: UInt64 = 1 << 30

    static let states: [(String, MachineCondition.Phase)] = [
        ("creating", .creating(.downloading(received: 34, total: 100))), ("creation-stopped", .creationInterrupted),
        ("waiting-to-start", .waitingToStart), ("starting", .starting), ("running", .running), ("paused", .paused),
        ("shutting-down", .stopping), ("stopped", .stopped), ("failed", .failed), ("suspended", .suspended),
    ]

    static func status(_ phase: MachineCondition.Phase) -> MachineStatus {
        MachineStatus(MachineCondition(phase: phase, pauseReason: phase == .paused ? .person : nil))
    }

    @Test func machineStatusLabelInEveryState() async throws {
        for (state, phase) in Self.states {
            let label = MachineStatusLabel(Self.status(phase))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
            try expectDrawn(
                await screenshots.shoot(
                    label, surface: "machine-status-label", state: state, size: CGSize(width: 220, height: 32)))
        }
        let all = VStack(alignment: .leading, spacing: 8) {
            ForEach(Self.states, id: \.0) { _, phase in
                MachineStatusLabel(Self.status(phase))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        try expectDrawn(
            await screenshots.shoot(
                all, surface: "machine-status-label", state: "every-state", size: CGSize(width: 220, height: 300)))
    }

    @Test func explanationInPlace() async throws {
        let failed = Explanation(
            problem: "“win11” could not start: the Mac’s disk is full.", suggestion: "Free some space, then start it.",
            actions: [.start(machine: "win11", withoutNetwork: true, queue: false), .startFromDisk(machine: "win11")])
        try expectDrawn(
            await screenshots.shoot(
                ExplanationView(failed) { _ in }.padding(16), surface: "explanation", state: "failed",
                size: CGSize(width: 440, height: 120)))
        let temporary = Explanation(
            problem: "The guest agent in “ubuntu” did not answer in time.", suggestion: "Try again in a moment.",
            kind: .temporary)
        try expectDrawn(
            await screenshots.shoot(
                ExplanationView(temporary).padding(16), surface: "explanation", state: "temporary",
                size: CGSize(width: 440, height: 90)))
    }

    @Test func resourceFields() async throws {
        let form = Form {
            Section("Resources") {
                ResourceField(Text(verbatim: "CPUs"), processors: .constant(4), in: 1...10)
                ResourceField(Text(verbatim: "Memory"), size: .constant(8 * Self.gib), in: 2 * Self.gib...24 * Self.gib)
                ResourceField(
                    Text(verbatim: "Disk"), size: .constant(64 * Self.gib), in: 32 * Self.gib...512 * Self.gib,
                    step: 8 * Self.gib)
            }
        }
        .formStyle(.grouped)
        try expectDrawn(
            await screenshots.shoot(
                form, surface: "resource-field", state: "creator", size: CGSize(width: 460, height: 200)))
        try expectDrawn(
            await screenshots.shoot(
                form, surface: "resource-field", state: "creator", size: CGSize(width: 340, height: 200), small: true))
    }

    @Test func takeSnapshotForm() async throws {
        let forms: [(String, MachineCondition, Bool, Bool)] = [
            ("running", MachineCondition(phase: .running), true, false),
            ("paused-without-memory", MachineCondition(phase: .paused, pauseReason: .person), false, false),
            ("stopped", MachineCondition(phase: .stopped), false, false),
            ("name-taken", MachineCondition(phase: .running), true, true),
        ]
        for (state, condition, memory, taken) in forms {
            let form = TakeSnapshotForm(
                name: .constant(taken ? "Before update" : ""), includesMemory: .constant(memory), machine: "ubuntu",
                condition: condition, memorySize: 8 * Self.gib, isNameTaken: taken)
            try expectDrawn(
                await screenshots.shoot(
                    form, surface: "take-snapshot-form", state: state, size: CGSize(width: 460, height: 260)))
        }
        let small = TakeSnapshotForm(
            name: .constant(""), includesMemory: .constant(true), machine: "ubuntu",
            condition: MachineCondition(phase: .running), memorySize: 8 * Self.gib)
        try expectDrawn(
            await screenshots.shoot(
                small, surface: "take-snapshot-form", state: "running", size: CGSize(width: 340, height: 280),
                small: true))
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}
