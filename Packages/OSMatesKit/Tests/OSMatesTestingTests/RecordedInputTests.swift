import OSMatesTesting
import Testing

// keyboard-wake's "fx23" and move to 700 500 on a 2880 x 1800 display, whose window's screen is 1440 x 900.
struct RecordedInputTests {
    static let once = [
        "hook key 46 down 00", "hook key 46 up 80", "hook key 58 down 00", "key F", "key X", "hook key 58 up 80",
        "hook key 32 down 00", "key D2", "hook key 32 up 80", "hook key 33 down 00", "key D3", "hook key 33 up 80",
        "hook move 700 500 0", "move 350 250 of 1440 900",
    ]

    static let pressed = ["46 down", "46 up", "58 down", "58 up", "32 down", "32 up", "33 down", "33 up"]

    static func hooksSaw(_ keys: [String]) -> String {
        "the hooks saw the keys \(keys), not \(pressed)"
    }

    static func faults(
        _ lines: [String], keys: [String] = ["F", "X", "D2", "D3"], point: (x: Int, y: Int) = (700, 500),
        pointer: (x: Int, y: Int) = (400, 300), display: (width: Double, height: Double) = (2880, 1800)
    ) -> [String] {
        RecordedInput.faults(
            in: lines.compactMap(RecordedInput.init), keys: keys, point: point, pointer: pointer, display: display)
    }

    @Test func readsTheHooksAndTheWindowsLines() {
        #expect(RecordedInput("hook move 700 500 0") == .hook("hook move 700 500 0"))
        #expect(RecordedInput("hook move 700 500 0")?.isHookMove == true)
        #expect(RecordedInput("hook key 46 down 00")?.isHookMove == false)
        #expect(RecordedInput("key D2") == .key("D2"))
        #expect(RecordedInput("move 350 250 of 1440 900") == .move(x: 350, y: 250, width: 1440, height: 900))
        #expect(RecordedInput("move 350 250") == nil)
    }

    // Key flags: 80 is up, 10 and 02 are injected. Move flags: 1 and 2 are injected.
    @Test func readsTheHooksKeysAndMoves() {
        #expect(RecordedInput("hook key 46 down 00")?.hookKey == RecordedInput.HookKey(virtualKey: 0x46, isUp: false))
        #expect(RecordedInput("hook key 4B up 80")?.hookKey == RecordedInput.HookKey(virtualKey: 0x4B, isUp: true))
        #expect(RecordedInput("hook key 46 down 10")?.hookKey?.isInjected == true)
        #expect(RecordedInput("hook key 46 up 82")?.hookKey?.isInjected == true)
        #expect(RecordedInput("hook key 46 down 01")?.hookKey?.isInjected == false, "LLKHF_EXTENDED")
        #expect(RecordedInput("hook key 46 down 00")?.hookKey?.description == "46 down")
        #expect(RecordedInput("hook key 46 up 90")?.hookKey?.description == "46 up injected")
        #expect(RecordedInput("hook move 700 500 0")?.hookKey == nil)
        #expect(RecordedInput("key F")?.hookKey == nil)
        #expect(RecordedInput("hook move 700 500 0")?.hookMove.map { [$0.x, $0.y] } == [700, 500])
        #expect(RecordedInput("hook move 700 500 0")?.hookMove?.isInjected == false)
        #expect(RecordedInput("hook move 700 500 1")?.hookMove?.isInjected == true)
        #expect(RecordedInput("hook move 700 500 2")?.hookMove?.isInjected == true)
        #expect(RecordedInput("hook key 46 down 00")?.hookMove == nil)
    }

    // The hook's wheel lines, with WM_MOUSEWHEEL's signed delta (ADR-0113).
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

    // Windows reads the keyboard and the tablet apart, so the hooks may see the move before or between the keys.
    @Test func theHooksTakeTheMoveBeforeOrBetweenTheKeys() {
        let move = "hook move 700 500 0"
        let keys = Self.once.filter { $0 != move }
        #expect(Self.faults([move] + keys).isEmpty)
        var between = keys
        between.insert(move, at: 1)
        #expect(Self.faults(between).isEmpty)
    }

    // Failed runs' lines: the hooks saw everything once, the window repeated moves where the pointer stood.
    @Test(arguments: [
        // 2026-11-05 and 11-08, on Windows' defaults on a 2560 x 1600 display: the pointer's place after the keys.
        [
            "hook key 46 down 00", "key F", "hook key 46 up 80", "hook key 58 down 00", "hook key 58 up 80",
            "hook key 32 down 00", "key X", "key D2", "hook key 32 up 80", "hook key 33 down 00", "key D3",
            "hook key 33 up 80", "move 200 150 of 1280 800", "hook move 700 500 0", "move 350 250 of 1280 800",
        ],
        [
            "hook key 46 down 00", "hook key 46 up 80", "hook key 58 down 00", "key F", "hook key 58 up 80", "key X",
            "hook key 32 down 00", "key D2", "hook key 32 up 80", "hook key 33 down 00", "key D3", "hook key 33 up 80",
            "move 200 150 of 1280 800", "hook move 700 500 0", "move 350 250 of 1280 800",
        ],
        // 2026-11-10, on Windows' defaults: the point three times after the keys.
        [
            "hook key 46 down 00", "hook key 46 up 80", "hook key 58 down 00", "hook key 58 up 80",
            "hook key 32 down 00", "hook key 32 up 80", "hook key 33 down 00", "hook key 33 up 80",
            "hook move 700 500 0", "key F", "key X", "key D2", "key D3", "move 350 250 of 1280 800",
            "move 350 250 of 1280 800", "move 350 250 of 1280 800",
        ],
    ])
    func theWindowsRepeatsOfTheFailedRunsPass(lines: [String]) {
        #expect(Self.faults(lines, display: (2560, 1600)).isEmpty, "\(lines)")
    }

    // The five failed runs of 2026-10-17 to 10-21: keys right, the window's move two or three times.
    @Test func theWindowsRepeatsOfTheFirstFailedRunsPass() {
        let move = "move 350 250 of 1440 900"
        // On Windows' defaults after 10 minutes without input, the same point again after the move.
        #expect(Self.faults(Self.once + [move]).isEmpty)
        #expect(Self.faults(Self.once + [move, move]).isEmpty)
        // In the second round with selective suspend, the pointer still at the first round's 600 400, 300 200 here.
        let round = [
            "hook key 4F down 00", "key O", "hook key 4F up 80", "hook key 4B down 00", "key K", "hook key 4B up 80",
            "hook move 700 500 0", move,
        ]
        func faults(_ lines: [String]) -> [String] {
            Self.faults(lines, keys: ["O", "K"], pointer: (600, 400))
        }
        #expect(faults(round).isEmpty)
        #expect(faults(round + [move]).isEmpty, "the same point again after the move")
        var previous = round
        previous.insert("move 300 200 of 1440 900", at: 6)
        #expect(faults(previous).isEmpty, "the previous round's point after the keys")
        #expect(faults([move] + round).isEmpty, "the point before the keys")
    }

    // A test patch that queued each tablet report twice: the hooks saw both, the window one move.
    @Test func aTabletReportTakenTwiceFails() {
        var lines = Self.once
        lines.insert("hook move 700 500 0", at: 13)
        #expect(Self.faults(lines) == ["the hooks saw 2 moves, not one"])
        #expect(Self.faults(lines + ["move 350 250 of 1440 900"]) == ["the hooks saw 2 moves, not one"])
    }

    // Waking the display has Windows send the window one move where the pointer stood, which no hook sees.
    @Test func theWakesMoveAtThePointerPasses() {
        var lines = Self.once
        lines.insert("move 200 150 of 1440 900", at: 12)
        #expect(Self.faults(lines).isEmpty)
        #expect(Self.faults(["move 200 150 of 1440 900"] + Self.once).isEmpty)
        lines.insert("move 200 150 of 1440 900", at: 12)
        #expect(Self.faults(lines).isEmpty)
    }

    @Test func aWindowMoveWhereThePointerDidNotStandFails() {
        var lines = Self.once
        lines.insert("move 275 225 of 1440 900", at: 12)
        #expect(Self.faults(lines) == ["the window got move 275 225 of 1440 900, where the pointer did not stand"])
    }

    @Test func theWindowsLastMoveIsAtThePoint() {
        #expect(
            Self.faults(Self.once + ["move 200 150 of 1440 900"]) == [
                "the window's last move to 200 150 is not at 350.25 250.25"
            ])
        #expect(Self.faults(Self.once.filter { !$0.hasPrefix("move ") }) == ["the window got no move"])
    }

    // A move back to where the pointer stood that the device reported counts, in the hooks and in the window.
    @Test func aReportedMoveToThePointerCounts() {
        let lines = Self.once + ["hook move 400 300 0", "move 200 150 of 1440 900"]
        #expect(
            Self.faults(lines) == [
                "the hooks saw 2 moves, not one", "the hooks saw a move to 400 300, not to 700 500",
                "the window's last move to 200 150 is not at 350.25 250.25",
            ])
    }

    // A move asked for next to the pointer lands where a wake's would.
    @Test func aMoveNextToThePointerIsTheOneAskedFor() {
        let keys = Self.once.filter { !$0.contains("move") }
        let once = keys + ["hook move 404 300 0", "move 202 150 of 1440 900"]
        #expect(Self.faults(once, point: (404, 300)).isEmpty)
        #expect(Self.faults(once + ["move 202 150 of 1440 900"], point: (404, 300)).isEmpty)
        #expect(
            Self.faults(once + ["hook move 404 300 0"], point: (404, 300)) == ["the hooks saw 2 moves, not one"])
    }

    // A hook Windows removed after its timeout sees nothing, and could not tell a report taken twice.
    @Test func hooksThatSawNoMoveFail() {
        #expect(Self.faults(Self.once.filter { !$0.hasPrefix("hook move") }) == ["the hooks saw 0 moves, not one"])
    }

    // The tablet's report lands on the display's pixel it was asked for.
    @Test func aHookMoveOffThePointFails() {
        let off = Self.once.map { $0.hasPrefix("hook move") ? "hook move 701 500 0" : $0 }
        #expect(Self.faults(off) == ["the hooks saw a move to 701 500, not to 700 500"])
    }

    @Test func aKeyTheHooksSawTwiceOrOutOfOrderFails() {
        var repeated = Self.once
        repeated.insert("hook key 58 down 00", at: 3)
        var seen = Self.pressed
        seen.insert("58 down", at: 2)
        #expect(Self.faults(repeated) == [Self.hooksSaw(seen)])
        let held = Self.once.filter { $0 != "hook key 33 up 80" }
        #expect(Self.faults(held) == [Self.hooksSaw(Array(Self.pressed.dropLast()))])
        var swapped = Self.once
        swapped.swapAt(0, 2)
        swapped.swapAt(1, 5)
        seen = Self.pressed
        seen.swapAt(0, 2)
        seen.swapAt(1, 3)
        #expect(Self.faults(swapped) == [Self.hooksSaw(seen)])
    }

    @Test func injectedInputFails() {
        let key = Self.once.map { $0 == "hook key 58 down 00" ? "hook key 58 down 10" : $0 }
        var seen = Self.pressed
        seen[2] = "58 down injected"
        #expect(Self.faults(key) == [Self.hooksSaw(seen)])
        let lower = Self.once.map { $0 == "hook key 33 up 80" ? "hook key 33 up 82" : $0 }
        seen = Self.pressed
        seen[7] = "33 up injected"
        #expect(Self.faults(lower) == [Self.hooksSaw(seen)])
        let move = Self.once.map { $0.hasPrefix("hook move") ? "hook move 700 500 1" : $0 }
        #expect(Self.faults(move) == ["the hooks saw an injected move to 700 500"])
    }

    @Test func aButtonOrAWheelTheHooksSawFails() {
        #expect(
            Self.faults(Self.once + ["hook button 0201 0", "hook button 0202 0"]) == [
                "the hooks saw more than the keys and the move: [hook button 0201 0, hook button 0202 0]"
            ])
        #expect(
            Self.faults(Self.once + ["hook wheel 020A -120 0"]) == [
                "the hooks saw more than the keys and the move: [hook wheel 020A -120 0]"
            ])
    }

    @Test func aMissingKeyOrAMoveOffThePointFails() {
        #expect(
            Self.faults(Self.once.filter { $0 != "key X" }) == [
                #"the window got the keys ["F", "D2", "D3"], not ["F", "X", "D2", "D3"]"#
            ])
        let off = Self.once.map { $0.hasPrefix("move ") ? "move 353 250 of 1440 900" : $0 }
        #expect(Self.faults(off) == ["the window's last move to 353 250 is not at 350.25 250.25"])
        var twice = Self.once
        twice.insert("key F", at: 4)
        #expect(
            Self.faults(twice) == [#"the window got the keys ["F", "F", "X", "D2", "D3"], not ["F", "X", "D2", "D3"]"#])
    }

    @Test func aKeyWithoutAVirtualKeyIsNamed() {
        let lines = ["key Return", "hook move 700 500 0", "move 350 250 of 1440 900"]
        #expect(Self.faults(lines, keys: ["Return"]) == [#"no virtual key for ["Return"]"#])
    }
}
