import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// Keys go to the frontmost app, so each waits for the menu bar.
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

    // The lowest line that reads `text`, as a window's button below its other text.
    func clicks(_ text: String) throws {
        let line = try #require(
            try lines().filter { $0.text == text }.max { $0.y < $1.y }, "\(text) in \(textOrError())")
        try vm("click", "\(line.x + line.width / 2)", "\(line.y + line.height / 2)")
    }

    // One menu bar line can hold several menus, so the click goes where the app's name is in it.
    func choosesFromAppMenu(_ item: String, of app: String) async throws {
        try await waitsForFront(app, before: item)
        let bar = try #require(
            try environment.screenLines(of: machine).filter { $0.y + $0.height <= height * 4 / 100 }
                .first { $0.text.contains(app) }, "\(app) in the menu bar: \(textOrError())")
        let name = try #require(bar.text.range(of: app))
        let middle = bar.text.distance(from: bar.text.startIndex, to: name.lowerBound) + app.count / 2
        try vm("click", "\(bar.x + bar.width * middle / bar.text.count)", "\(bar.y + bar.height / 2)")
        var entry: ScreenText?
        #expect(
            try await shows { lines in
                entry = lines.first { $0.text.hasPrefix(item) }
                return entry != nil
            }, "\(item) in \(app)'s menu: \(textOrError())")
        let chosen = try #require(entry)
        try vm("click", "\(chosen.x + chosen.width / 2)", "\(chosen.y + chosen.height / 2)")
    }

    // Keys typed before the password field asks are lost (ADR-0037).
    func signsIn(as name: String, password: String) async throws {
        if try await !shows(timeout: .seconds(120), { $0.contains { $0.text == name } }) {
            try vm("key", "escape")
        }
        #expect(
            try await shows(timeout: .seconds(30)) { $0.contains { $0.text == name } },
            "\(name) at the login window: \(textOrError())")
        try clicks(name)
        #expect(
            try await shows(timeout: .seconds(30)) { $0.contains { $0.text.contains("Password") } },
            "\(name)'s password field: \(textOrError())")
        try vm("type", password + "\n")
    }

    // A sheet's Skip comes before the pane behind it.
    func passesSetupAssistant() async throws {
        let answers = ["Skip", "Set Up Later", "Not Now", "Don't Use", "Continue", "Get Started"]
        var answered: [String] = []
        let deadline = ContinuousClock.now + .seconds(600)
        while ContinuousClock.now < deadline {
            let shown = try lines()
            if frontmostApp(in: shown)?.hasPrefix("Finder") == true {
                print("Setup Assistant for a new account: \(answered.joined(separator: ", ")).")
                return
            }
            let button = answers.lazy.compactMap { answer in
                shown.filter { $0.text == answer }.max { $0.y < $1.y }
            }.first
            guard let button else {
                try await Task.sleep(for: .seconds(2))
                continue
            }
            try vm("click", "\(button.x + button.width / 2)", "\(button.y + button.height / 2)")
            answered.append(button.text)
            // The next pane slides in; its buttons read before then would answer this pane twice.
            _ = try await environment.eventually(timeout: .seconds(15)) {
                try lines().map(\.text) != shown.map(\.text)
            }
        }
        Issue.record("Setup Assistant after \(answered): \(textOrError())")
    }

    // The middle of the lowest line that reads `text`, or that starts with it.
    func click(text: String) throws {
        let line = try #require(
            try lines().filter { $0.text == text || $0.text.hasPrefix(text) }.max { $0.y < $1.y },
            "\(text) in \(textOrError())")
        try vm("click", "\(line.x + line.width / 2)", "\(line.y + line.height / 2)")
    }

    // The switch at the end of the row that `text` names, as a person clicks it: right of the text, along the middle
    // of its line, the first run of grey wider than 20 pixels that is not the row's own colour. The screenshot goes
    // with the test.
    func clickSwitch(inRowOf text: String) throws {
        let line = try #require(try lines().first { $0.text == text }, "\(text) in \(textOrError())")
        let file = environment.workDirectory.appending(path: "\(machine)-switch.png")
        defer { try? FileManager.default.removeItem(at: file) }
        try vm("screenshot", "--output", file.path)
        let data = try Data(contentsOf: file)
        Attachment.record(data, named: "\(machine)-switch.png")
        let image = try TestPattern.image(fromPNG: data)
        let width = image.width
        var pixels = [UInt8](repeating: 0, count: width * image.height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: &pixels, width: width, height: image.height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: image.height))
        let y = line.y + line.height / 2
        func colour(_ x: Int) -> (Int, Int, Int) {
            let index = (y * width + x) * 4
            return (Int(pixels[index]), Int(pixels[index + 1]), Int(pixels[index + 2]))
        }
        let row = colour(min(width - 1, line.x + line.width + 8))
        func isSwitchGrey(_ x: Int) -> Bool {
            let (red, green, blue) = colour(x)
            let grey = max(red, green, blue) - min(red, green, blue) <= 10 && (120...245).contains(red)
            return grey && abs(red - row.0) + abs(green - row.1) + abs(blue - row.2) > 12
        }
        var run: Int?
        for x in (line.x + line.width + 8)...width {
            if x < width, isSwitchGrey(x) {
                run = run ?? x
                continue
            }
            if let first = run, x - first > 20 {
                try vm("click", "\((first + x - 1) / 2)", "\(y)")
                return
            }
            run = nil
        }
        Issue.record("No switch right of \(text) at y \(y), the row's colour \(row)")
    }

    // macOS asks for the account's password before a privacy setting changes; keys before the field shows are lost.
    func authenticates(password: String) async throws {
        #expect(
            try await shows(timeout: .seconds(30)) { $0.contains { $0.text.contains("Password") } },
            "the authentication sheet: \(textOrError())")
        try vm("type", password + "\n")
    }

    // The line's box can include the back and forward buttons, so the click goes a line's height in from its end.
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
