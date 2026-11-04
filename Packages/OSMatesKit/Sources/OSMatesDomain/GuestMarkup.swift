import Foundation

// How text the guest made reaches agents: between <guest-data> tags in text, as {"guest_data": ...} in JSON, and
// within a result's budget (ADR-0102).
public enum GuestMarkup {
    public static let tag = "guest-data"
    public static let key = "guest_data"
    // Set in an encoder's userInfo, HostText encodes as one string with inline marks.
    public static let encodingKey: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "com.osmates.guestMarkup") else {
            preconditionFailure("CodingUserInfoKey takes any string")
        }
        return key
    }()
    public static let inlineLimit = GuestText.maximumLength
    public static let resultBudget = 32 << 10
    public static let errorLimit = 4000
    // What vm_run's workspace report may quote of the guest's paths before its output.
    public static let reportShare = 8 << 10
    public static let ellipsis = "…"

    public enum Source: String, Sendable, CaseIterable {
        case stdout, stderr, file
        case clipboardText = "clipboard-text"
        case clipboardFiles = "clipboard-files"
        case consoleLog = "console-log"
        case workerLog = "worker-log"
        case eventsLog = "events-log"
        // Names and Host values the guest sent, as its filter logged them (ADR-0086).
        case egressLog = "egress-log"
        case screenText = "screen-text"
        case elements, patch

        public static func stream(_ stream: GuestOutputStream) -> Source {
            stream == .standardOutput ? .stdout : .stderr
        }
    }

    // Charged the larger of an item's text and JSON, as a client shows its model one or the other.
    public struct Budget: Hashable, Sendable {
        public private(set) var remaining: Int

        public init(_ bytes: Int = GuestMarkup.resultBudget) {
            remaining = bytes
        }

        public mutating func charge(text: Int, json: Int) -> Bool {
            let cost = max(text, json)
            guard cost <= remaining else { return false }
            remaining -= cost
            return true
        }
    }

    // MARK: - Inline

    public static func inline(_ text: String) -> String {
        "<\(tag)>" + value(text) + "</\(tag)>"
    }

    // Past the budget the quote is an ellipsis; the sentence around it names where the rest is.
    public static func inline(_ text: String, budget: inout Budget) -> String {
        let shown = value(text)
        let fits = budget.charge(text: shown.utf8.count, json: jsonSize(of: shown))
        return "<\(tag)>" + (fits ? shown : ellipsis) + "</\(tag)>"
    }

    // The escaped and cut text an inline mark shows, which a value's {"guest_data": ...} holds too.
    public static func value(_ text: String) -> String {
        GuestText.inlineEscaped(defused(text))
    }

    // MARK: - Blocks

    public struct Payload: Hashable, Sendable {
        // The block, with its tags on lines of their own; empty for no bytes.
        public var text: String
        // The bytes shown as a string, or in base64 with `encoding`.
        public var value: String
        public var encoding: String?
        // What the guest had, and how many of its bytes are shown.
        public var bytes: Int
        public var shown: Int

        public init(text: String, value: String, encoding: String?, bytes: Int, shown: Int) {
            self.text = text
            self.value = value
            self.encoding = encoding
            self.bytes = bytes
            self.shown = shown
        }
    }

    // Hidden characters make the JSON's value base64, as a client that writes the JSON again would show them raw.
    public static func payload(
        _ data: Data, source: Source, totalBytes: Int? = nil, fromEnd: Bool = false, isEnd: Bool = false,
        cap: Int? = nil, budget: inout Budget
    ) -> Payload {
        let total = totalBytes ?? data.count
        let room = min(budget.remaining, cap ?? .max)
        guard !data.isEmpty else {
            return Payload(text: "", value: "", encoding: nil, bytes: total, shown: 0)
        }
        let bytes = [UInt8](data)
        guard let whole = wholeCharacters(of: bytes, fromEnd: fromEnd, isEnd: isEnd), !whole.isEmpty,
            let text = String(validating: bytes[whole], as: UTF8.self)
        else {
            var shown = min(bytes.count, room / 4 * 3)
            // The next page starts on a character where the bytes are UTF-8 after all.
            if !fromEnd, shown < bytes.count {
                var back = 0
                while back < 3, shown - back > 1, bytes[shown - back] & 0xC0 == 0x80 { back += 1 }
                shown -= back
            }
            let page = fromEnd ? Data(bytes.suffix(shown)) : Data(bytes.prefix(shown))
            let encoded = page.base64EncodedString()
            _ = budget.charge(text: encoded.utf8.count, json: encoded.utf8.count)
            return Payload(
                text: block(encoded, source: source, bytes: total, shown: shown, encoding: "base64"), value: encoded,
                encoding: "base64", bytes: total, shown: shown)
        }
        let scalars = Array(text.unicodeScalars)
        let anyHidden = scalars.contains(where: GuestText.isHidden)
        let defused = defusedFlags(scalars)
        var (textCost, jsonCost, kept, keptBytes) = (0, 0, 0, 0)
        for index in fromEnd ? Array(scalars.indices.reversed()) : Array(scalars.indices) {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            let textNext = textCost + blockSize(scalar, followedBy: next, defused: defused[index])
            let jsonNext = anyHidden ? base64Size(keptBytes + scalar.utf8.count) : jsonCost + jsonSize(of: scalar)
            guard max(textNext, jsonNext) <= room else { break }
            (textCost, jsonCost) = (textNext, jsonNext)
            kept += 1
            keptBytes += scalar.utf8.count
        }
        // CR LF stays together.
        if !fromEnd, kept > 0, kept < scalars.count, scalars[kept - 1] == "\r", scalars[kept] == "\n" {
            kept -= 1
            keptBytes -= 1
        }
        let range = fromEnd ? (scalars.count - kept)..<scalars.count : 0..<kept
        var page = ""
        page.unicodeScalars.append(contentsOf: scalars[range])
        let shownText = escapedBlock(Array(scalars[range]), defused: Array(defused[range]))
        let pageJSON = jsonSize(of: page)
        let isBase64 = page.unicodeScalars.contains(where: GuestText.isHidden) || pageJSON > room
        let value = isBase64 ? Data(page.utf8).base64EncodedString() : page
        _ = budget.charge(text: shownText.utf8.count, json: isBase64 ? value.utf8.count : pageJSON)
        return Payload(
            text: block(shownText, source: source, bytes: total, shown: keptBytes, encoding: nil), value: value,
            encoding: isBase64 ? "base64" : nil, bytes: total, shown: keptBytes)
    }

    // Lines a listing shows, each charged with its JSON object, until the budget ends. `bytes` and `shown` count the
    // guest's lines as it wrote them, each with its line end.
    public static func listing(_ lines: [String], jsonSizes: [Int], source: Source, budget: inout Budget)
        -> (block: String, shown: Int)
    {
        var shown: [String] = []
        for (index, line) in defused(lines: lines).enumerated() {
            let escaped = GuestText.escaped(line)
            let json = index < jsonSizes.count ? jsonSizes[index] : 0
            guard budget.charge(text: escaped.utf8.count + 1, json: json) else { break }
            shown.append(escaped)
        }
        guard !lines.isEmpty else { return ("", 0) }
        let all = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        let kept = lines.prefix(shown.count).reduce(0) { $0 + $1.utf8.count + 1 }
        return (
            block(shown.joined(separator: "\n"), source: source, bytes: all, shown: kept, encoding: nil), shown.count
        )
    }

    public static func block(_ text: String, source: Source, bytes: Int, shown: Int, encoding: String?) -> String {
        let encoded = encoding.map { " encoding=\"\($0)\"" } ?? ""
        return "<\(tag) source=\"\(source.rawValue)\" bytes=\"\(bytes)\" shown=\"\(shown)\"\(encoded)>\n" + text
            + "\n</\(tag)>"
    }

    // MARK: - Defusing

    // The closing tag can never occur inside a mark: a guest's `<`, small or full-width, that would open or close
    // the tag is written as an escape, past white space, invisible characters, one slash, case and width.
    public static func defused(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        let flags = defusedFlags(scalars)
        guard flags.contains(true) else { return text }
        var result = ""
        for (scalar, flag) in zip(scalars, flags) {
            if flag {
                result += GuestText.spelled(scalar)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // Lines as a listing's block shows them, one under another: a `<` that ends a line can open a tag with the next.
    public static func defused(lines: [String]) -> [String] {
        let scalars = lines.map { Array($0.unicodeScalars) }
        let flags = defusedFlags(Array(scalars.joined(separator: ["\n"])))
        var start = 0
        return zip(lines, scalars).map { text, line in
            let range = start..<start + line.count
            start = range.upperBound + 1
            guard flags[range].contains(true) else { return text }
            var result = ""
            for (scalar, flag) in zip(line, flags[range]) {
                if flag {
                    result += GuestText.spelled(scalar)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
            return result
        }
    }

    private static let openers: Set<UInt32> = [0x3C, 0xFE64, 0xFF1C]
    private static let name = Array(tag.unicodeScalars)

    private static func defusedFlags(_ scalars: [Unicode.Scalar]) -> [Bool] {
        scalars.indices.map { index in openers.contains(scalars[index].value) && opensTag(scalars, after: index) }
    }

    private static func opensTag(_ scalars: [Unicode.Scalar], after index: Int) -> Bool {
        var position = index + 1
        var slashes = 0
        // Folded a letter at a time, until one leaves the tag: a letter that folds to two, as U+FB06 does to "st",
        // counts as both.
        var word: [Unicode.Scalar] = []
        while position < scalars.count, word.count < name.count {
            let scalar = scalars[position]
            position += 1
            if scalar.properties.isDefaultIgnorableCodePoint { continue }
            let letters = folded(scalar)
            if word.isEmpty {
                if scalar.properties.isWhitespace { continue }
                if letters == ["/"], slashes == 0 {
                    slashes += 1
                    continue
                }
            }
            word += letters
            guard name.starts(with: word.prefix(name.count)) else { return false }
        }
        return word.count >= name.count
    }

    // ASCII folds to its lower case; the rest goes through Foundation, which knows case and width.
    private static func folded(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        guard scalar.isASCII else {
            return Array(
                String(scalar).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).unicodeScalars)
        }
        let value = UInt8(scalar.value)
        return [Unicode.Scalar((0x41...0x5A).contains(value) ? value + 0x20 : value)]
    }

    // MARK: - Sizes

    // The bytes of whole characters: a page from the start leaves out a character its end cuts, one from the end a
    // character its start cuts. Nil when bytes inside are not UTF-8, as at an offset inside a character.
    private static func wholeCharacters(of bytes: [UInt8], fromEnd: Bool, isEnd: Bool) -> Range<Int>? {
        var lower = 0
        var upper = bytes.count
        if fromEnd {
            var leading = 0
            while leading < min(3, bytes.count), bytes[leading] & 0xC0 == 0x80 { leading += 1 }
            lower = leading
        } else if !isEnd {
            var start = bytes.count - 1
            var steps = 0
            while start > 0, bytes[start] & 0xC0 == 0x80, steps < 3 {
                start -= 1
                steps += 1
            }
            let lead = bytes[start]
            let length = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
            if start + length > bytes.count { upper = start }
        }
        guard lower <= upper, String(validating: bytes[lower..<upper], as: UTF8.self) != nil else { return nil }
        return lower..<upper
    }

    private static func blockSize(_ scalar: Unicode.Scalar, followedBy next: Unicode.Scalar?, defused: Bool) -> Int {
        switch scalar {
        case "\n", "\t": 1
        case "\r" where next == "\n": 0
        case _ where defused || GuestText.isControl(scalar) || GuestText.isHidden(scalar):
            GuestText.spelled(scalar).utf8.count
        default: scalar.utf8.count
        }
    }

    private static func escapedBlock(_ scalars: [Unicode.Scalar], defused: [Bool]) -> String {
        var text = ""
        for (index, scalar) in scalars.enumerated() {
            if defused[index] {
                text += GuestText.spelled(scalar)
            } else {
                text.unicodeScalars.append(scalar)
            }
        }
        return GuestText.escapedBlock(text)
    }

    // The bytes a string takes in a JSON message of `osmates mcp`, whose transport writes DEL, C1 and hidden
    // characters as \u escapes.
    public static func jsonSize(of text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + jsonSize(of: $1) }
    }

    static func jsonSize(of scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0x22, 0x5C, 0x08, 0x09, 0x0A, 0x0C, 0x0D: 2
        case 0x00..<0x20, 0x7F...0x9F: 6
        case _ where GuestText.isHidden(scalar): scalar.value > 0xFFFF ? 12 : 6
        default: scalar.utf8.count
        }
    }

    static func base64Size(_ bytes: Int) -> Int {
        (bytes + 2) / 3 * 4
    }
}
