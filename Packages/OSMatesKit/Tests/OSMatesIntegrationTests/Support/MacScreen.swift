import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A macOS machine's screen as `vm text` reads it, without the icons in front of names; keys go to the frontmost app,
// so each waits for the menu bar.
struct MacScreen {
    let machine: String
    let height: Int
    let environment: IntegrationEnvironment

    func vm(_ arguments: String...) throws {
        try IntegrationEnvironment.run(environment.cli, ["vm", arguments[0], machine] + arguments.dropFirst())
    }

    func lines() throws -> [ScreenText] {
        MacScreenText.withoutIcons(try environment.screenLines(of: machine))
    }

    // For a failure's message.
    func textOrError() -> String {
        do {
            return try lines().map(\.text).joined(separator: " | ")
        } catch {
            return "\(error)"
        }
    }

    func shows(timeout: Duration = .seconds(10), _ condition: ([ScreenText]) -> Bool) async throws -> Bool {
        try await environment.eventually(timeout: timeout) { condition(try lines()) }
    }

    func frontmostApp(in lines: [ScreenText]) -> String? {
        MacScreenText.frontmostApp(in: lines, height: height)
    }

    func waitsForFront(_ app: String, before input: String, timeout: Duration = .seconds(10)) async throws {
        var front: String?
        let isFront = try await environment.eventually(timeout: timeout) {
            front = frontmostApp(in: try lines())
            return front?.hasPrefix(app) == true
        }
        try #require(isFront, "\(input) is for \(app), and the menu bar shows \(front ?? "nothing")")
    }

    func key(_ keys: String, to app: String) async throws {
        try await waitsForFront(app, before: keys)
        try vm("key", keys)
    }

    func type(_ text: String, to app: String) async throws {
        try await waitsForFront(app, before: "Typing", timeout: .seconds(30))
        try vm("type", text)
    }

    // Finder's Go menu, as a first login's Spotlight finds nothing while it indexes; typing before the prompt is lost.
    func opensTerminal(user: String) async throws {
        try await key("shift+cmd+u", to: "Finder")
        #expect(
            try await shows(timeout: .seconds(30)) { $0.contains { $0.text == "Utilities" } },
            "Finder's Utilities: \(textOrError())")
        try await type("Terminal", to: "Finder")
        try await key("cmd+o", to: "Finder")
        try await waitsForFront("Terminal", before: "Typing", timeout: .seconds(60))
        #expect(
            try await shows(timeout: .seconds(60)) { $0.contains { $0.text.contains("\(user)@") } },
            "Terminal's prompt: \(textOrError())")
    }

    // A window's title is its topmost line with the folder's name; a click there changes no selection. The line's box
    // can take in the back and forward buttons, so the click goes a line's height in from its end, on the name.
    func clickTitle(_ title: String) async throws {
        #expect(try await shows(timeout: .seconds(30)) { $0.contains { $0.text == title } }, "the window \(title)")
        let line = try #require(try lines().filter { $0.text == title }.min { $0.y < $1.y })
        try vm("click", "\(line.x + line.width - line.height)", "\(line.y + line.height / 2)")
    }

    func centre(of text: String, in lines: [ScreenText]) throws -> DisplayPoint {
        let line = try #require(lines.first { $0.text.hasPrefix(text) }, "\(text) in \(lines.map(\.text))")
        return DisplayPoint(x: line.x + line.width / 2, y: line.y + line.height / 2)
    }

    func scrolls(
        at point: DisplayPoint, _ axis: String, _ notches: String, until shown: ([ScreenText]) -> Bool
    ) async throws -> Int? {
        for turn in 1...5 {
            try vm("scroll", "\(point.x)", "\(point.y)", axis, notches)
            if try await shows(timeout: .seconds(3), shown) { return turn }
        }
        return nil
    }

    static func once(_ lines: [ScreenText]) -> [String: ScreenText] {
        Dictionary(grouping: lines, by: \.text).compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    // The numbers of the lines that name rows or levels, such as 7 for 'row 007'.
    static func numbers(after prefix: String, in lines: [ScreenText]) -> [Int] {
        lines.compactMap { line in
            guard let range = line.text.range(of: prefix) else { return nil }
            return Int(line.text[range.upperBound...].prefix { $0.isNumber })
        }
    }
}
