import Foundation
import OSMatesDomain
import Testing

// Scrolls in notches and pixels, checked by where named lines move, as a line's travel is the app's (ADR-0067).
extension IntegrationTests.MacOS {
    func scrollsFinderAndSystemSettings(_ screen: MacScreen) async throws {
        let session = try MCPSession(environment: screen.environment, machine: screen.machine)
        defer { session.close() }
        do {
            // Hidden, Terminal stays out of the way of the windows the step opens, and of their keys.
            try await screen.key("cmd+h", to: "Terminal")
            _ = try screen.environment.osmatesSSH(
                screen.machine,
                """
                mkdir -p ~/Scrolling/rows && for i in $(seq -w 1 120); do : > ~/Scrolling/rows/"row $i"; done \
                && mkdir -p ~/Scrolling/'\(Self.levels.joined(separator: "/"))' && open ~/Scrolling/rows
                """)
            try await scrollsFinderList(screen, session)
            try await scrollsFinderColumns(screen, session)
            try await scrollsSystemSettings(screen, session)
            try await scrollsSystemSettingsSideways(screen, session)
        } catch {
            try? await bringsTerminalBack(screen)
            throw error
        }
        try await bringsTerminalBack(screen)
    }

    private static let levels = (1...12).map { String(format: "level %02d", $0) }

    // Down and up by notches and by pixels, and 1000 notches to the list's end.
    private func scrollsFinderList(_ screen: MacScreen, _ session: MCPSession) async throws {
        try await screen.clickTitle("rows")
        try await screen.key("cmd+2", to: "Finder")
        #expect(try await screen.shows { $0.contains { $0.text.hasPrefix("row 001") } }, "Finder's list")
        // As the report had it: the pointer elsewhere first.
        try screen.vm("move", "10", "10")
        let first = try screen.lines()
        let anchor = try screen.centre(of: "row 003", in: first)
        let top = try #require(first.first { $0.text.hasPrefix("row 001") }).y
        let largest = try #require(MacScreen.numbers(after: "row ", in: first).max())
        func movedDown(_ lines: [ScreenText]) -> Bool {
            let rows = MacScreen.numbers(after: "row ", in: lines)
            return (rows.min() ?? 1) > 1 && (rows.max() ?? 0) > largest
        }
        func backAtTheTop(_ lines: [ScreenText]) -> Bool {
            lines.contains { $0.text.hasPrefix("row 001") && abs($0.y - top) <= 4 }
        }

        var down: [ScreenText] = []
        let turns = try await screen.scrolls(at: anchor, "--dy", "10") { lines in
            down = lines
            return movedDown(lines)
        }
        #expect(turns != nil, "Finder's list did not scroll down: \(screen.textOrError())")
        if let turns {
            let rows = (MacScreen.numbers(after: "row ", in: down).min() ?? 1) - 1
            print("Finder's list: \(turns * 10) notches moved its top row by \(rows) rows.")
        }
        #expect(
            try await screen.scrolls(at: anchor, "--dy", "-10", until: backAtTheTop) != nil,
            "Finder's list did not scroll up: \(screen.textOrError())")

        let mcpDown = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [
                    [
                        "action": "scroll", "coordinate": [anchor.x, anchor.y], "scroll_direction": "down",
                        "scroll_amount": 10,
                    ]
                ],
            ])
        #expect(mcpDown["isError"] as? Bool != true, "\(mcpDown)")
        #expect(MCPSession.text(of: mcpDown).contains("The screen changed"), "\(mcpDown)")
        #expect(
            try await screen.shows { (MacScreen.numbers(after: "row ", in: $0).min() ?? 1) > 1 },
            "input_actions did not scroll Finder's list down")
        let mcpUp = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [["action": "scroll", "x": anchor.x, "y": anchor.y, "scroll_x": 0, "scroll_y": -1000]],
            ])
        #expect(mcpUp["isError"] as? Bool != true, "\(mcpUp)")
        #expect(try await screen.shows(backAtTheTop), "1000 pixels up did not bring 'row 001' back")

        try screen.vm("scroll", "\(anchor.x)", "\(anchor.y)", "--dy", "1000")
        #expect(try await screen.shows { $0.contains { $0.text.hasPrefix("row 120") } }, "1000 notches to the end")
        try screen.vm("scroll", "\(anchor.x)", "\(anchor.y)", "--dy", "-1000")
        #expect(try await screen.shows(backAtTheTop), "1000 notches back to the top")
    }

    // Finder's column view left and right. The title names the last level, so the checks go by the smallest.
    private func scrollsFinderColumns(_ screen: MacScreen, _ session: MCPSession) async throws {
        _ = try screen.environment.osmatesSSH(
            screen.machine, "open ~/Scrolling/'\(Self.levels.joined(separator: "/"))'")
        try await screen.clickTitle("level 12")
        try await screen.key("cmd+3", to: "Finder")
        #expect(
            try await screen.shows { MacScreen.numbers(after: "level ", in: $0).count >= 3 }, "Finder's columns")
        let first = try screen.lines()
        let shown = try #require(MacScreen.numbers(after: "level ", in: first).min())
        try #require(shown > 1, "the window shows every level: \(first.map(\.text))")
        let anchor = try screen.centre(of: String(format: "level %02d", shown), in: first)
        func smallest(_ lines: [ScreenText]) -> Int {
            MacScreen.numbers(after: "level ", in: lines).min() ?? shown
        }

        #expect(
            try await screen.scrolls(at: anchor, "--dx", "-10") { smallest($0) < shown } != nil,
            "Finder's columns did not scroll left: \(screen.textOrError())")
        #expect(
            try await screen.scrolls(at: anchor, "--dx", "10") { smallest($0) == shown } != nil,
            "Finder's columns did not scroll right: \(screen.textOrError())")

        // A column is about 25 lines wide on macOS 27, so 10 notches can stop short of the next level's name.
        let left = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [
                    [
                        "action": "scroll", "coordinate": [anchor.x, anchor.y], "scroll_direction": "left",
                        "scroll_amount": 30,
                    ]
                ],
            ])
        #expect(left["isError"] as? Bool != true, "\(left)")
        #expect(MCPSession.text(of: left).contains("The screen changed"), "\(left)")
        #expect(try await screen.shows { smallest($0) < shown }, "input_actions did not scroll the columns left")
        let right = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [["action": "scroll", "x": anchor.x, "y": anchor.y, "scroll_x": 3000, "scroll_y": 0]],
            ])
        #expect(right["isError"] as? Bool != true, "\(right)")
        #expect(try await screen.shows { smallest($0) == shown }, "3000 pixels right did not bring the columns back")

        try await screen.key("cmd+opt+w", to: "Finder")
        #expect(
            try await screen.shows { !$0.contains { $0.text.hasPrefix("row ") || $0.text.hasPrefix("level ") } },
            "Finder's windows did not close")
    }

    // Not clicked, since it gets no key: a scroll goes to the window under the pointer.
    private func scrollsSystemSettings(_ screen: MacScreen, _ session: MCPSession) async throws {
        _ = try screen.environment.osmatesSSH(
            screen.machine, "open 'x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension'")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { $0.contains { $0.text == "Location Services" } },
            "Privacy & Security")
        let first = try screen.lines()
        let anchor = try screen.centre(of: "Location Services", in: first)
        let top = try #require(first.first { $0.text == "Location Services" }).y
        // By lines shown once that moved up in their column; new text could be the menu bar's clock.
        let placed = MacScreen.once(first)
        func movedDown(_ lines: [ScreenText]) -> Bool {
            MacScreen.once(lines).contains { text, line in
                placed[text].map { line.y < $0.y - 10 && abs(line.x - $0.x) <= 4 } ?? false
            }
        }
        func backAtTheTop(_ lines: [ScreenText]) -> Bool {
            lines.contains { $0.text == "Location Services" && abs($0.y - top) <= 4 }
        }

        #expect(
            try await screen.scrolls(at: anchor, "--dy", "10", until: movedDown) != nil,
            "System Settings did not scroll down: \(screen.textOrError())")
        #expect(
            try await screen.scrolls(at: anchor, "--dy", "-10", until: backAtTheTop) != nil,
            "System Settings did not scroll up: \(screen.textOrError())")

        let down = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [
                    [
                        "action": "scroll", "coordinate": [anchor.x, anchor.y], "scroll_direction": "down",
                        "scroll_amount": 10,
                    ]
                ],
            ])
        #expect(down["isError"] as? Bool != true, "\(down)")
        #expect(MCPSession.text(of: down).contains("The screen changed"), "\(down)")
        #expect(try await screen.shows(movedDown), "input_actions did not scroll System Settings down")
        let up = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [["action": "scroll", "x": anchor.x, "y": anchor.y, "scroll_x": 0, "scroll_y": -1000]],
            ])
        #expect(up["isError"] as? Bool != true, "\(up)")
        #expect(try await screen.shows(backAtTheTop), "1000 pixels up did not bring System Settings back")
    }

    // Wallpaper's rows scroll sideways and open at their left end; the first row starts with Golden Gate on macOS 27.
    private func scrollsSystemSettingsSideways(_ screen: MacScreen, _ session: MCPSession) async throws {
        _ = try screen.environment.osmatesSSH(
            screen.machine, "open 'x-apple.systempreferences:com.apple.Wallpaper-Settings.extension'")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { $0.contains { $0.text == "Golden Gate" } },
            "Wallpaper: \(screen.textOrError())")
        let start = try #require(try screen.lines().first { $0.text == "Golden Gate" })
        let anchor = DisplayPoint(x: start.x + start.width / 2, y: start.y + start.height / 2)
        func inItsRow(_ line: ScreenText) -> Bool {
            line.text == "Golden Gate" && abs(line.y - start.y) <= 10
        }
        func movedRight(_ lines: [ScreenText]) -> Bool {
            !lines.contains { inItsRow($0) && $0.x >= start.x - 10 }
        }
        func backAtTheStart(_ lines: [ScreenText]) -> Bool {
            lines.contains { inItsRow($0) && abs($0.x - start.x) <= 4 }
        }

        #expect(
            try await screen.scrolls(at: anchor, "--dx", "10", until: movedRight) != nil,
            "Wallpaper's row did not scroll right: \(screen.textOrError())")
        #expect(
            try await screen.scrolls(at: anchor, "--dx", "-10", until: backAtTheStart) != nil,
            "Wallpaper's row did not scroll left: \(screen.textOrError())")

        let right = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [
                    [
                        "action": "scroll", "coordinate": [anchor.x, anchor.y], "scroll_direction": "right",
                        "scroll_amount": 10,
                    ]
                ],
            ])
        #expect(right["isError"] as? Bool != true, "\(right)")
        #expect(MCPSession.text(of: right).contains("The screen changed"), "\(right)")
        #expect(try await screen.shows(movedRight), "input_actions did not scroll Wallpaper's row right")
        let left = try session.call(
            "input_actions",
            [
                "vm": screen.machine,
                "actions": [["action": "scroll", "x": anchor.x, "y": anchor.y, "scroll_x": -1000, "scroll_y": 0]],
            ])
        #expect(left["isError"] as? Bool != true, "\(left)")
        #expect(try await screen.shows(backAtTheStart), "1000 pixels left did not bring Golden Gate back")
    }

    // Terminal back in front, for the lock screen's check, showing what the paste step echoed.
    func bringsTerminalBack(_ screen: MacScreen) async throws {
        _ = try screen.environment.osmatesSSH(
            screen.machine, "pkill -x 'System Settings'; rm -rf ~/Scrolling; open -a Terminal")
        #expect(
            try await screen.shows(timeout: .seconds(30)) { lines in
                screen.frontmostApp(in: lines)?.hasPrefix("Terminal") == true
                    && lines.contains { $0.text.contains("Xin chào") }
                    && !lines.contains { $0.text.hasPrefix("row ") || $0.text.hasPrefix("level ") }
            }, "Terminal is back: \(screen.textOrError())")
    }
}
