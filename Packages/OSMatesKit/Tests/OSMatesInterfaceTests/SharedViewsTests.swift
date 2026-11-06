import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct SharedViewsTests {
    static let gib: UInt64 = 1 << 30

    @Test func aSizeStepsToTheNextWholeStep() {
        let range = 2 * Self.gib...16 * Self.gib
        let half = 7 * Self.gib + Self.gib / 2
        #expect(ResourceField.stepped(half, up: true, step: Self.gib, in: range) == 8 * Self.gib)
        #expect(ResourceField.stepped(half, up: false, step: Self.gib, in: range) == 7 * Self.gib)
        #expect(ResourceField.stepped(8 * Self.gib, up: true, step: Self.gib, in: range) == 9 * Self.gib)
        #expect(ResourceField.stepped(8 * Self.gib, up: false, step: Self.gib, in: range) == 7 * Self.gib)
        #expect(ResourceField.stepped(16 * Self.gib, up: true, step: Self.gib, in: range) == 16 * Self.gib)
        #expect(ResourceField.stepped(2 * Self.gib, up: false, step: Self.gib, in: range) == 2 * Self.gib)
        let disks = 32 * Self.gib...512 * Self.gib
        #expect(ResourceField.stepped(60 * Self.gib, up: true, step: 8 * Self.gib, in: disks) == 64 * Self.gib)
        #expect(ResourceField.stepped(60 * Self.gib, up: false, step: 8 * Self.gib, in: disks) == 56 * Self.gib)
    }

    // Leaving a size field as it was keeps the value, which its text may not hold to the byte; what was typed commits
    // once, so Return and then leaving the field change nothing more.
    @Test func aSizeFieldCommitsOnlyWhatWasTyped() {
        let range = 2 * Self.gib...16 * Self.gib
        let odd: UInt64 = 2049 << 20
        let shown = Formats.sizeField(odd)
        #expect(ResourceField.committed(shown, shown: shown, to: odd, in: range) == odd)
        let typed = ResourceField.committed("4097 MB", shown: shown, to: odd, in: range)
        #expect(typed == 4097 << 20)
        let again = Formats.sizeField(typed)
        #expect(ResourceField.committed(again, shown: again, to: typed, in: range) == typed)
        #expect(ResourceField.committed("eight", shown: shown, to: odd, in: range) == odd)
        #expect(ResourceField.committed("64", shown: shown, to: odd, in: range) == 16 * Self.gib)
        let disks = 32 * Self.gib...512 * Self.gib
        let imported = 64 * Self.gib + 512
        let text = Formats.sizeField(imported)
        #expect(ResourceField.committed(text, shown: text, to: imported, in: disks) == imported)
    }

    @Test func voiceOverReadsATypedSizeWithItsUnit() {
        #expect(ResourceField.spoken("8") == Formats.size(8 * Self.gib))
        #expect(ResourceField.spoken("512 MB") == Formats.size(512 << 20))
        #expect(ResourceField.spoken("eight") == "eight")
    }

    // The catalog's plural, which the key alone would get wrong.
    @Test func voiceOverReadsProcessorsWithTheirUnit() {
        #expect(ResourceField.processors(1) == "1 CPU")
        #expect(ResourceField.processors(4) == "4 CPUs")
    }

    @Test func theSnapshotNoteSaysWhatARevertDoes() {
        func note(_ condition: MachineCondition, includesMemory: Bool) -> String {
            TakeSnapshotForm.note(
                memory: MachineActions(condition).snapshotMemory, includesMemory: includesMemory, condition: condition)
        }
        let running = MachineCondition(phase: .running)
        #expect(note(running, includesMemory: true).contains("with its apps open"))
        #expect(note(running, includesMemory: false).contains("writes what it holds to its disks first"))
        let paused = MachineCondition(phase: .paused, pauseReason: .person)
        #expect(note(paused, includesMemory: false).contains("as after a power cut"))
        #expect(note(MachineCondition(phase: .stopped), includesMemory: true).contains("only its disks"))
        #expect(note(MachineCondition(phase: .suspended), includesMemory: false).contains("saved memory is left out"))
    }

    @Test func anExplanationWarnsOnlyWhenTheSameRequestCanWorkLater() {
        #expect(ExplanationView.symbolName(of: .temporary) == "exclamationmark.triangle.fill")
        #expect(ExplanationView.symbolName(of: .failed) == "xmark.octagon.fill")
        #expect(ExplanationView.symbolName(of: .wrongInput) == "xmark.octagon.fill")
    }
}
