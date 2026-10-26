import OSMatesDomain
import OSMatesTesting
import Testing

// The disk image's window as `vm text` read it in group run 1 on macOS 27, the app's icon in its row, the alias's not.
struct FinderListTests {
    static func line(_ text: String, x: Int, y: Int, width: Int, height: Int) -> ScreenText {
        ScreenText(text: text, confidence: 1, x: x, y: y, width: width, height: height)
    }

    static let window = [
        line("OSMates", x: 779, y: 356, width: 126, height: 26),
        line("Name", x: 687, y: 419, width: 71, height: 21),
        line("Applications", x: 670, y: 476, width: 155, height: 31),
        line("• OSMates", x: 636, y: 523, width: 151, height: 25),
        line("^ Date Modified", x: 1570, y: 418, width: 193, height: 21),
        line("Today at 12:06 PM", x: 1612, y: 477, width: 226, height: 29),
        line("Today at 12:05 PM", x: 1616, y: 523, width: 222, height: 30),
        line("13 bytes Alias", x: 2039, y: 477, width: 193, height: 29),
        line("48.3 MB Application", x: 2039, y: 523, width: 272, height: 25),
    ]

    @Test func findsTheAppsRowBesideApplicationsAndNotTheWindowsTitle() throws {
        let lines = MacScreenText.withoutIcons(Self.window)

        let rows = try #require(FinderList.rows(named: "OSMates", beside: "Applications", in: lines))

        #expect(rows.row == Self.line("OSMates", x: 636, y: 523, width: 151, height: 25))
        #expect(rows.beside == Self.window[2])
    }

    @Test func skipsTheSidebarsRowsOfTheSameNames() throws {
        let sidebar = [
            Self.line("Applications", x: 452, y: 470, width: 150, height: 26),
            Self.line("OSMates", x: 452, y: 516, width: 110, height: 26),
        ]
        let lines = MacScreenText.withoutIcons(sidebar + Self.window)

        let rows = try #require(FinderList.rows(named: "OSMates", beside: "Applications", in: lines))

        #expect(rows.row.x == 636 && rows.beside.x == 670)
        #expect(FinderList.rows(named: "OSMates", beside: "Applications", in: sidebar)?.row == sidebar[1])
    }

    @Test func pairsNoRowsOfOtherColumns() {
        let lines = [
            Self.line("OSMates", x: 636, y: 523, width: 151, height: 25),
            Self.line("Applications", x: 1612, y: 476, width: 155, height: 31),
        ]

        #expect(FinderList.rows(named: "OSMates", beside: "Applications", in: lines) == nil)
    }
}
