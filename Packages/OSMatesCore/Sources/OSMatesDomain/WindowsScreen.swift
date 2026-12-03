import Foundation

// What Windows' stop screen names, as "Stop code: PHASE1_INITIALIZATION_FAILED (0x32)".
// The name is read off the guest's screen, so it stays a guest piece; the number is checked hexadecimal.
public struct WindowsStopCode: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    public var name: String?
    public var code: UInt32?

    public init(name: String? = nil, code: UInt32? = nil) {
        self.name = name
        self.code = code
    }

    public var hex: String? {
        code.map { "0x" + String($0, radix: 16, uppercase: true) }
    }

    public var text: HostText {
        switch (name, hex) {
        case (let name?, let hex?): "Stop code: \(guest: name) (\(host: hex))"
        case (let name?, nil): "Stop code: \(guest: name)"
        case (nil, let hex?): "Stop code: \(host: hex)"
        case (nil, nil): "Stop code unknown"
        }
    }

    public var description: String {
        text.description
    }
}

// The guest paints its screen, so only these fields of what Vision read are kept, and nothing else of it.
public enum WindowsScreen {
    public struct UpdateWork: Hashable, Sendable {
        // From 0 to 100.
        public var percent: Int?

        public init(percent: Int? = nil) {
            self.percent = percent
        }
    }

    static let nameLength = 3...64

    // The first line that starts with "Stop code"; Vision may read an underscore as a space.
    public static func stopCode(in lines: [ScreenText]) -> WindowsStopCode? {
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespaces)
            guard text.lowercased().hasPrefix("stop code") else { continue }
            var rest = text.dropFirst("stop code".count).drop { $0 == " " }
            if rest.first == ":" { rest = rest.dropFirst() }
            let found = WindowsStopCode(name: name(in: rest), code: code(in: rest))
            return found.name == nil && found.code == nil ? nil : found
        }
        return nil
    }

    private static func name(in rest: Substring) -> String? {
        let words = rest.prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces).split(
            separator: " ", omittingEmptySubsequences: false)
        let isName =
            !words.isEmpty
            && words.allSatisfy { word in
                !word.isEmpty && word.unicodeScalars.allSatisfy { isNameCharacter($0) }
            }
        guard isName else { return nil }
        let name = words.joined(separator: "_")
        return nameLength.contains(name.count) ? name : nil
    }

    private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "_"
    }

    private static func code(in rest: Substring) -> UInt32? {
        guard let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") else { return nil }
        let inside = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        guard inside.lowercased().hasPrefix("0x") else { return nil }
        let digits = inside.dropFirst(2)
        guard digits.isASCIIHex(count: 1...8, allowingUppercase: true) else { return nil }
        return UInt32(digits, radix: 16)
    }

    // BitLocker's screens before Windows starts, for its recovery key, a PIN or a startup key. The name is not
    // translated, and nothing else Windows shows before its agent answers has it (ADR-0172).
    public static func showsBitLocker(in lines: [ScreenText]) -> Bool {
        lines.contains { $0.text.lowercased().contains("bitlocker") }
    }

    // What Windows shows while it installs updates, in its shutdown or at its next start. Windows RE's and BitLocker's
    // recovery screens are not update work.
    static let updatePhrases = [
        "working on updates", "configuring windows updates", "don't turn off your", "do not turn off your",
        "keep your computer on",
    ]

    public static func updateWork(in lines: [ScreenText]) -> UpdateWork? {
        let texts = lines.map { $0.text.replacing("\u{2019}", with: "'").lowercased() }
        let worded = texts.filter { text in updatePhrases.contains { text.contains($0) } }
        guard !worded.isEmpty else { return nil }
        let percent =
            worded.lazy.compactMap { firstPercent(in: $0) }.first
            ?? texts.lazy.compactMap { text in isPercentLine(text) ? firstPercent(in: text) : nil }.first
        return UpdateWork(percent: percent)
    }

    // "19% complete", "You're 30% there." as Windows 11 26H2 words it, or the percent alone on its line.
    private static func isPercentLine(_ text: String) -> Bool {
        var line = Substring(text.trimmingCharacters(in: .whitespaces))
        if line.hasPrefix("you're ") { line = line.dropFirst("you're ".count) }
        guard line.first?.isNumber == true else { return false }
        let rest = line.drop { $0.isNumber }.trimmingCharacters(in: .whitespaces)
        return ["%", "% complete", "% complete.", "% there", "% there."].contains(rest)
    }

    // The first number followed by a percent sign, when it is 0 to 100.
    private static func firstPercent(in text: String) -> Int? {
        var digits = ""
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
            } else if character == "%", !digits.isEmpty {
                return Int(digits).flatMap { (0...100).contains($0) ? $0 : nil }
            } else if character == " ", !digits.isEmpty {
                continue
            } else {
                digits = ""
            }
        }
        return nil
    }
}
