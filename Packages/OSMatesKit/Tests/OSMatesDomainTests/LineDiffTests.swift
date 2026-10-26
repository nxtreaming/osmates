import Foundation
import Testing

@testable import OSMatesDomain

// Myers' line diff on bytes, bounded (ADR-0082 point 9).
@Suite struct LineDiffTests {
    func lines(_ text: String) -> LineDiff.Lines {
        LineDiff.Lines(Array(text.utf8))
    }

    // The edit script's kept and added lines give the new version, its kept and removed ones the old.
    func check(
        _ old: String, _ new: String, edits expected: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let (a, b) = (lines(old), lines(new))
        let script = LineDiff.editScript(a, b)
        var rebuiltOld: [UInt8] = []
        var rebuiltNew: [UInt8] = []
        var edits = 0
        for line in script {
            switch line {
            case .context(let o, let n):
                #expect(a[o] == b[n], sourceLocation: sourceLocation)
                rebuiltOld += a[o]
                rebuiltNew += b[n]
            case .removed(let o):
                rebuiltOld += a[o]
                edits += 1
            case .added(let n):
                rebuiltNew += b[n]
                edits += 1
            }
        }
        #expect(rebuiltOld == Array(old.utf8), sourceLocation: sourceLocation)
        #expect(rebuiltNew == Array(new.utf8), sourceLocation: sourceLocation)
        if let expected {
            #expect(edits == expected, "a shortest script", sourceLocation: sourceLocation)
        }
    }

    @Test func findsShortestScripts() {
        check("a\nb\nc\na\nb\nb\na\n", "c\nb\na\nb\na\nc\n", edits: 5)
        check("a\nb\nc\n", "a\nb\nc\n", edits: 0)
        check("a\nb\nc\n", "a\nx\nc\n", edits: 2)
        check("a\nb\nc\nd\n", "b\nc\nd\ne\n", edits: 2)
        check("x\ny\nz\n", "1\n2\n3\n", edits: 6)
        check("one\ntwo", "one\ntwo\n", edits: 2)
    }

    @Test func goesFromNothingAndBack() {
        check("", "a\nb\n", edits: 2)
        check("a\nb\n", "", edits: 2)
        check("", "", edits: 0)
    }

    @Test func joinsHunksWhoseContextWouldMeet() {
        let old = (1...20).map { "\($0)\n" }.joined()
        var near = (1...20).map { "\($0)\n" }
        near[4] = "five\n"
        near[10] = "eleven\n"
        let joined = LineDiff.hunks(lines(old), lines(near.joined()))
        #expect(joined.count == 1)
        #expect(joined.first?.oldStart == 1 && joined.first?.oldCount == 13)
        var far = (1...20).map { "\($0)\n" }
        far[1] = "two\n"
        far[17] = "eighteen\n"
        let apart = LineDiff.hunks(lines(old), lines(far.joined()))
        #expect(apart.map(\.oldStart) == [0, 14])
        #expect(apart.map(\.oldCount) == [5, 6])
    }

    @Test func makesOneReplacementPastItsBounds() {
        let old = (0..<12_000).map { "line \($0)\n" }.joined()
        let new = (0..<12_000).map { "line \($0 % 2 == 0 ? $0 : -$0)\n" }.joined()
        let script = LineDiff.editScript(lines(old), lines(new))
        // The common first line stays; everything else goes and comes back.
        #expect(script.first == .context(old: 0, new: 0))
        #expect(script.dropFirst().prefix { if case .removed = $0 { true } else { false } }.count == 11_999)
        check(old, new)

        let side = String(repeating: String(repeating: "x", count: (1 << 20) - 1) + "\n", count: 9)
        let big = LineDiff.editScript(lines(side), lines(side + "y\n"))
        #expect(big.allSatisfy { if case .context = $0 { false } else { true } }, "a 9 MiB side is not searched")
    }
}
