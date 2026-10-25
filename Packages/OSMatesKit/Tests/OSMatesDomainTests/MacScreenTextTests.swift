import OSMatesDomain
import Testing

// Lines as `vm text` read them on macOS 27.0.1 (26A434) at 2880x1800, in the MacOS suite's runs of 2026-10-20.
struct MacScreenTextTests {
    static func line(_ text: String, x: Int, y: Int, width: Int = 120, height: Int = 26) -> ScreenText {
        ScreenText(text: text, confidence: 1, x: x, y: y, width: width, height: height)
    }

    @Test func readsTheFrontAppFromAFirstLoginsMenuBarReadAsOneLine() {
        let lines = [
            Self.line("• Finder File Edit View Go Window Help", x: 25, y: 4, width: 741, height: 51),
            Self.line("Q 8 Tue Oct 20 11:51 AM", x: 2428, y: 13, width: 419, height: 34),
            Self.line("Software Update", x: 2273, y: 121, width: 222, height: 29),
        ]

        let front = MacScreenText.frontmostApp(in: lines, height: 1800)

        #expect(front == "Finder File Edit View Go Window Help")
    }

    @Test func readsTheFrontAppFromAMenuBarReadWordByWord() {
        let lines = [
            Self.line("Finders", x: 99, y: 11, width: 94, height: 32),
            Self.line("File", x: 222, y: 13, width: 54, height: 33),
            Self.line("Q 8 Tue Oct 20 11:28 AM", x: 2428, y: 13, width: 419, height: 34),
        ]
        let terminal = [Self.line("Terminal Shell Edit View Window Help", x: 79, y: 12, width: 662, height: 34)]

        #expect(MacScreenText.frontmostApp(in: lines, height: 1800)?.hasPrefix("Finder") == true)
        #expect(MacScreenText.frontmostApp(in: terminal, height: 1800)?.hasPrefix("Terminal") == true)
    }

    @Test func passesOverTheAppleMenuReadAsALineOfItsOwn() {
        let lines = [
            Self.line("•", x: 25, y: 12, width: 40, height: 34),
            Self.line("Finder", x: 103, y: 12, width: 91, height: 32),
        ]

        #expect(MacScreenText.frontmostApp(in: lines, height: 1800) == "Finder")
    }

    @Test func takesTheMenuBarOnlyFromTheTopOfTheScreen() {
        let lines = [Self.line("Finder", x: 103, y: 80, width: 91, height: 32)]

        #expect(MacScreenText.frontmostApp(in: lines, height: 1800) == nil)
    }

    @Test func dropsTheIconsInFrontOfFindersRowsAndKeepsTheirBoxes() {
        let lines = [
            Self.line("A row 001", x: 921, y: 418, width: 138),
            Self.line("+ row 002", x: 921, y: 464, width: 138),
            Self.line("row 003", x: 938, y: 510, width: 121),
            Self.line("• row 006", x: 925, y: 649, width: 134),
        ]

        let named = MacScreenText.withoutIcons(lines)

        #expect(named.map(\.text) == ["row 001", "row 002", "row 003", "row 006"])
        #expect(named.map(\.x) == lines.map(\.x))
        #expect(named.map(\.width) == lines.map(\.width))
    }

    @Test func readsAWindowsTitleBehindItsButtonsAndItsColumnsBehindTheirIcons() {
        let lines = [
            Self.line("< > level 12", x: 959, y: 330, width: 255, height: 38),
            Self.line("• level 12", x: 1105, y: 329, width: 147, height: 36),
            Self.line("- level 11", x: 1026, y: 418, width: 121),
            Self.line("• rows", x: 1051, y: 276, width: 109, height: 30),
        ]

        #expect(MacScreenText.withoutIcons(lines).map(\.text) == ["level 12", "level 12", "level 11", "rows"])
    }

    @Test func leavesOutLinesOfIconsAlone() {
        let lines = [
            Self.line("< >", x: 954, y: 330, width: 100, height: 34),
            Self.line("J", x: 2256, y: 1679, width: 46, height: 59),
            Self.line("Golden Gate", x: 1247, y: 862, width: 130),
        ]

        #expect(MacScreenText.withoutIcons(lines).map(\.text) == ["Golden Gate"])
    }

    @Test func keepsLinesThatStartWithAWordOrANumber() {
        let texts = [
            "Location Services", "2g Shared", "5", "11 12 13 14 15 16 17", "installer: The install was successful",
            "[osmates@osmatess-Virtual-Machine ~ % sudo installer -pkg '/Volumes/My Shared Files/OSMates Agent.pkg'",
        ]

        let named = MacScreenText.withoutIcons(texts.enumerated().map { Self.line($1, x: 100, y: 200 + 40 * $0) })

        #expect(named.map(\.text) == texts)
    }

    // zsh's prompt is `<user>@<host> ~ %`; another account whose name ends in the user's is not it (ADR-0080).
    @Test func showsThePromptOfTheAccount() {
        let prompt = [Self.line("ana@ana-Virtual-Machine ~ %", x: 700, y: 460)]
        let read = [Self.line("[osmates@osmatess-Virtual-Machine ~ % sudo installer", x: 700, y: 460)]

        #expect(MacScreenText.showsPrompt(of: "ana", in: prompt))
        #expect(!MacScreenText.showsPrompt(of: "an", in: prompt))
        #expect(!MacScreenText.showsPrompt(of: "na", in: prompt))
        #expect(MacScreenText.showsPrompt(of: "osmates", in: read))
        #expect(!MacScreenText.showsPrompt(of: "ana", in: [Self.line("banana@mac ~ %", x: 700, y: 460)]))
        #expect(MacScreenText.showsPrompt(of: "ana", in: [Self.line("banana@mac ~ % ana@mac", x: 700, y: 460)]))
        #expect(!MacScreenText.showsPrompt(of: "ana", in: [Self.line("Last login: Tue", x: 700, y: 420)]))
    }
}
