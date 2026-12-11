#if DEBUG
    import Foundation
    import OSMatesDomain
    import OSMatesPresentation
    import Testing

    // The guest checks' commands to a Debug worker's apps-only view, and what they measure of the frames
    // (ADR-0249 point 16).
    @Suite struct AppsOnlyCheckCommandTests {
        static func command(_ line: String) -> AppsOnlyCheckCommand? {
            try? AppsOnlyCheckCommand.parse(line)?.command.get()
        }

        @Test func readsEachCommand() {
            #expect(AppsOnlyCheckCommand.parse("12 state")?.sequence == 12)
            #expect(Self.command("1 open /tmp/check results/a.jsonl") == .open(results: "/tmp/check results/a.jsonl"))
            #expect(Self.command("2 state") == .state)
            #expect(Self.command("3 report") == .report)
            #expect(
                Self.command("4 launch Microsoft.WindowsNotepad_8wekyb3d8bbwe!App")
                    == .launch(app: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
            #expect(Self.command("5 type 655 hello world 2") == .type(window: 655, text: "hello world 2"))
            #expect(Self.command("6 click 655 1200 80") == .click(window: 655, x: 1200, y: 80))
            #expect(Self.command("7 minimise 655") == .minimise(655))
            #expect(Self.command("8 restore 655") == .restore(655))
            #expect(Self.command("9 close 655") == .close(655))
            #expect(Self.command("10 watch") == .watch)
            #expect(Self.command("11 apps") == .apps)
            #expect(Self.command("12 icon Microsoft.Windows.Explorer") == .icon(app: "Microsoft.Windows.Explorer"))
            #expect(Self.command("13 act 655 focus") == .act(window: 655, .focus))
            #expect(
                Self.command("14 act 655 place 10 20 810 620")
                    == .act(window: 655, .place(GuestWindowList.Frame(left: 10, top: 20, right: 810, bottom: 620))))
            #expect(Self.command("15 act 655 maximize") == .act(window: 655, .maximize))
            #expect(Self.command("16 arrange 655 700 12") == .arrange([655, 700, 12]))
            #expect(Self.command("17 type-desktop abc 1") == .typeDesktop(text: "abc 1"))
            #expect(Self.command("18 marks") == .marks)
            #expect(Self.command("19 events") == .events)
        }

        @Test func refusesWhatItCannotDo() {
            #expect(AppsOnlyCheckCommand.parse("state") == nil, "no sequence")
            #expect(AppsOnlyCheckCommand.parse("x state") == nil)
            for line in [
                "1 open results.jsonl", "2 type 655 Hello", "3 type 655", "4 click 655 1", "5 minimise", "6 launch",
                "7 state now", "8 wave 655", "9 act 655", "10 act 655 place 1 2 3", "11 act 655 wave", "12 arrange",
                "13 arrange 655 x", "14 type-desktop Hi", "15 watch now", "16 icon", "17 events now",
            ] {
                #expect(Self.command(line) == nil, "\(line)")
                #expect(AppsOnlyCheckCommand.parse(line) != nil, "\(line) has its sequence")
            }
        }

        static func pixels(width: Int, height: Int, colour: [UInt8]) -> Data {
            Data((0..<width * height).flatMap { _ in colour })
        }

        static func isBlack(_ data: Data, _ rect: DisplayRect) -> Bool {
            data.withUnsafeBytes { AppsOnlyCheckPixels.isBlack($0, bytesPerRow: 256, in: rect) }
        }

        static func changedWidth(_ data: Data, since before: Data, _ rect: DisplayRect) -> Int {
            data.withUnsafeBytes { AppsOnlyCheckPixels.changedWidth(from: before, to: $0, bytesPerRow: 256, in: rect) }
        }

        @Test func aBlackRectangleIsBlack() {
            let dark = Self.pixels(width: 64, height: 32, colour: [10, 10, 10, 255])
            let rect = DisplayRect(x: 8, y: 4, width: 32, height: 16)
            #expect(Self.isBlack(dark, rect))
            #expect(!Self.isBlack(Self.pixels(width: 64, height: 32, colour: [200, 200, 200, 255]), rect))
            #expect(!Self.isBlack(dark, DisplayRect(x: 40, y: 0, width: 32, height: 8)), "past the buffer")
        }

        @Test func measuresHowWideAWindowChanged() throws {
            var data = Self.pixels(width: 64, height: 32, colour: [200, 200, 200, 255])
            let rect = DisplayRect(x: 8, y: 4, width: 40, height: 20)
            let before = try #require(data.withUnsafeBytes { AppsOnlyCheckPixels.copy($0, bytesPerRow: 256, of: rect) })
            #expect(before.count == 40 * 20 * 4)
            #expect(Self.changedWidth(data, since: before, rect) == 0)
            // Columns 20 and 28 of the window change on one row and column 23 on another: 9 wide.
            for x in [20, 28] {
                data[(4 + 10) * 256 + (8 + x) * 4] = 0
            }
            data[(4 + 12) * 256 + (8 + 23) * 4 + 1] = 0
            #expect(Self.changedWidth(data, since: before, rect) == 9)
        }

        @Test func percentilesAreTheNearestRank() {
            let times = (1...20).map { Duration.milliseconds($0) }
            #expect(AppsOnlyCheckPixels.percentile(50, of: times.reversed()) == .milliseconds(10))
            #expect(AppsOnlyCheckPixels.percentile(95, of: times) == .milliseconds(19))
            #expect(AppsOnlyCheckPixels.percentile(100, of: times) == .milliseconds(20))
            #expect(AppsOnlyCheckPixels.percentile(50, of: []) == nil)
        }
    }
#endif
