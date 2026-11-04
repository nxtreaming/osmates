import OSMatesClients
import Testing

@Suite struct LogTailFollowerTests {
    @Test func printsOnlyWhatFollowsTheOverlap() {
        var follower = LogTailFollower(printed: "a\nb\nc")
        #expect(follower.next("b\nc\nd\ne") == (["d", "e"], false))
        #expect(follower.next("c\nd\ne") == ([], false))
    }

    // A record the log repeats, with the same millisecond, is a new line once the whole run before it matches.
    @Test func keepsALineThatRepeatsTheLastPrinted() {
        var follower = LogTailFollower(printed: "x\ny\nsame")
        #expect(follower.next("y\nsame\nsame") == (["same"], false))
    }

    @Test func saysWhenMoreCameThanATailHolds() {
        var follower = LogTailFollower(printed: "a\nb")
        #expect(follower.next("e\nf") == (["e", "f"], true))
        #expect(follower.next("e\nf") == ([], false))
    }
}
