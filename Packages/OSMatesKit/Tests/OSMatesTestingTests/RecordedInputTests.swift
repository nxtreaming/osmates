import OSMatesTesting
import Testing

// keyboard-wake typing "fx23" and moving to 700 500 on the 2880 x 1800 display of a clone of winbase-dd8add0, whose
// window's screen is 1440 x 900, as the runs of 2026-10-24 and 25 recorded it.
struct RecordedInputTests {
    static let once = [
        "hook key 46 down 00", "hook key 46 up 80", "hook key 58 down 00", "key F", "key X", "hook key 58 up 80",
        "hook key 32 down 00", "key D2", "hook key 32 up 80", "hook key 33 down 00", "key D3", "hook key 33 up 80",
        "hook move 700 500 0", "move 350 250 of 1440 900",
    ]

    static func faults(_ lines: [String]) -> [String] {
        RecordedInput.faults(
            in: lines.compactMap(RecordedInput.init), keys: ["F", "X", "D2", "D3"], point: (700, 500),
            display: (2880, 1800))
    }

    @Test func readsTheHooksAndTheWindowsLines() {
        #expect(RecordedInput("hook move 700 500 0") == .hook("hook move 700 500 0"))
        #expect(RecordedInput("hook move 700 500 0")?.isHookMove == true)
        #expect(RecordedInput("hook key 46 down 00")?.isHookMove == false)
        #expect(RecordedInput("key D2") == .key("D2"))
        #expect(RecordedInput("move 350 250 of 1440 900") == .move(x: 350, y: 250, width: 1440, height: 900))
        #expect(RecordedInput("move 350 250") == nil)
    }

    // WE-09: the hook's wheel lines, with WM_MOUSEWHEEL's signed delta (ADR-0113).
    @Test func readsTheWheelsMessages() {
        #expect(
            RecordedInput("hook wheel 020A -30 0")?.wheel == RecordedInput.Wheel(message: "020A -30", isInjected: false)
        )
        #expect(RecordedInput("hook wheel 020E 60 1")?.wheel?.isInjected == true)
        #expect(RecordedInput("hook move 700 500 0")?.wheel == nil)
        #expect(RecordedInput("hook wheel 020A -30 0")?.isHookMove == false)
    }

    @Test func readsTheRawInputsMice() throws {
        let line = #"raw \\?\HID#VID_1209&PID_0006#7&1a2b&0&0000#{378de44c} 0 10 -3 1 cursor 700 450 of 1440 900"#
        let raw = try #require(RecordedInput.RawMouse(line))
        #expect(raw.isRelative && raw.deltaX == 10 && raw.deltaY == -3 && raw.buttonFlags == 1)
        #expect(raw.isFrom(product: "0006") && !raw.isFrom(product: "0002"))
        #expect(raw.cursor == (700, 450, 1440, 900))
        #expect(RecordedInput(line) == nil, "keyboard-wake's faults leave it out")
        let absolute = try #require(RecordedInput.RawMouse("raw x 1 16384 16384 0 cursor 0 0 of 1440 900"))
        #expect(!absolute.isRelative)
    }

    @Test func anInputSeenOnceHasNoFault() {
        #expect(Self.faults(Self.once).isEmpty)
    }

    @Test func takesTheWindowsMoveBeforeOrBetweenTheKeys() {
        let move = "move 350 250 of 1440 900"
        var between = Self.once.filter { $0 != move }
        between.insert(move, at: 4)
        #expect(Self.faults(between).isEmpty)
        #expect(Self.faults([move] + Self.once.filter { $0 != move }).isEmpty)
    }

    // A test patch that queued each tablet report twice: the hooks saw both, the window one move.
    @Test func aTabletReportTakenTwiceFails() {
        var lines = Self.once
        lines.insert("hook move 700 500 0", at: 13)
        #expect(Self.faults(lines) == ["the hooks saw 2 moves, not one"])
    }

    // FX-38: the window recorded the move twice while the hooks saw it once.
    @Test func aWindowMoveRecordedTwiceFails() {
        #expect(Self.faults(Self.once + ["move 350 250 of 1440 900"]) == ["the window got 2 moves, not one"])
    }

    // A hook Windows removed after its timeout sees nothing, and could not tell a report taken twice.
    @Test func hooksThatSawNoMoveFail() {
        #expect(Self.faults(Self.once.filter { !$0.hasPrefix("hook move") }) == ["the hooks saw 0 moves, not one"])
    }

    @Test func aMissingKeyOrAMoveOffThePointFails() {
        #expect(
            Self.faults(Self.once.filter { $0 != "key X" }) == [
                #"the window got the keys ["F", "D2", "D3"], not ["F", "X", "D2", "D3"]"#
            ])
        let off = Self.once.map { $0.hasPrefix("move ") ? "move 353 250 of 1440 900" : $0 }
        #expect(Self.faults(off) == ["the window's move to 353 250 is not at 350.25 250.25"])
    }
}
