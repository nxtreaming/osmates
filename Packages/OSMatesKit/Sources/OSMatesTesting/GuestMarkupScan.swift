import Foundation
import OSMatesDomain

// Reads MCP results as a client hands them to its model and says where the guest's words got out of their marks or
// past their bounds (ADR-0102). Over Foundation JSON, so the unit and integration tests read the same way.
public enum GuestMarkupScan {
    public static let formLimit = 50_000

    private static let open = "<\(GuestMarkup.tag)"
    private static let close = "</\(GuestMarkup.tag)>"

    // A tools/call result, as the object JSONSerialization gives.
    public static func problems(inResult result: Any, canary: String = HostileGuest.canary) -> [String] {
        guard let result = result as? [String: Any] else { return ["The result is not an object."] }
        var problems: [String] = []
        let isError = result["isError"] as? Bool == true
        var textGuest = 0
        for item in result["content"] as? [[String: Any]] ?? [] where item["type"] as? String == "text" {
            let text = item["text"] as? String ?? ""
            let scan = scanText(text, canary: canary)
            problems += scan.problems
            textGuest += scan.guestBytes
            if text.count >= formLimit {
                problems.append("A text content has \(text.count) characters.")
            }
            if isError, text.count > GuestMarkup.errorLimit {
                problems.append("An error has \(text.count) characters.")
            }
        }
        if textGuest > GuestMarkup.resultBudget {
            problems.append("The text holds \(textGuest) bytes of the guest's text.")
        }
        if let structured = result["structuredContent"] {
            problems += scanStructured(structured, canary: canary)
        }
        return problems
    }

    // A message of OSMates' that may quote the guest inline: a JSON-RPC error's, a progress notification's or a task's.
    public static func problems(inMessage text: String, isError: Bool = false, canary: String = HostileGuest.canary)
        -> [String]
    {
        var problems = scanText(text, canary: canary).problems
        if isError, text.count > GuestMarkup.errorLimit {
            problems.append("An error message has \(text.count) characters.")
        }
        return problems
    }

    // A value the runner made, encoded with `GuestMarkup.encodingKey`: the canary only inside an inline mark or at
    // one of `guestPaths`.
    public static func problems(inEncoded data: Data, guestPaths: [GuestPath], canary: String = HostileGuest.canary)
        -> [String]
    {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return ["The value is not JSON."]
        }
        var problems: [String] = []
        walk(json, path: []) { path, text in
            guard !GuestFields.isGuest(path, in: guestPaths) else { return }
            if outsideMarks(text).localizedCaseInsensitiveContains(canary) {
                problems.append("\(path.joined(separator: ".")) holds the guest's words unmarked: \(text.prefix(120))")
            }
        }
        return problems
    }

    // MARK: - Text

    struct TextScan {
        var problems: [String] = []
        var guestBytes = 0
    }

    // By scalars, as a model reads: a guest's combining mark after a tag's `>`, or a prefix before its `<`, joins the
    // tag in one character, which a search by characters would not find.
    static func scanText(_ text: String, canary: String) -> TextScan {
        var scan = TextScan()
        if let scalar = text.unicodeScalars.first(where: isRaw) {
            scan.problems.append("A raw U+\(hex(scalar)) is in the text.")
        }
        var outside = ""
        var rest = Substring(text)
        while let start = rest.range(of: open, options: .literal) {
            outside += rest[..<start.lowerBound]
            let after = rest[start.upperBound...]
            if after.unicodeScalars.first == ">" {
                guard let end = after.range(of: close, options: .literal) else {
                    scan.problems.append("An inline mark is not closed.")
                    return scan
                }
                let inside = after[after.unicodeScalars.index(after: after.startIndex)..<end.lowerBound]
                if inside.range(of: open, options: .literal) != nil {
                    scan.problems.append("A mark is inside another.")
                }
                if inside.utf8.count > GuestMarkup.inlineLimit {
                    scan.problems.append("An inline mark holds \(inside.utf8.count) bytes.")
                }
                scan.guestBytes += guestBytes(inside)
                rest = after[end.upperBound...]
            } else if after.unicodeScalars.starts(with: " source=\"".unicodeScalars) {
                let atLineStart =
                    start.lowerBound == text.startIndex
                    || text.unicodeScalars[text.unicodeScalars.index(before: start.lowerBound)] == "\n"
                guard atLineStart, let lineEnd = after.unicodeScalars.firstIndex(of: "\n") else {
                    scan.problems.append("A block's opening tag is not on a line of its own.")
                    return scan
                }
                scan.problems += attributeProblems(String(after[..<lineEnd]))
                let body = after[after.unicodeScalars.index(after: lineEnd)...]
                guard let end = body.range(of: "\n" + close, options: .literal) else {
                    scan.problems.append("A block is not closed on a line of its own.")
                    return scan
                }
                let inside = body[..<end.lowerBound]
                if inside.range(of: open, options: .literal) != nil || inside.range(of: close, options: .literal) != nil
                {
                    scan.problems.append("A block holds a tag.")
                }
                scan.guestBytes += inside.utf8.count
                rest = body[end.upperBound...]
                if let next = rest.unicodeScalars.first, next != "\n" {
                    scan.problems.append("A block's closing tag is not on a line of its own.")
                }
            } else {
                scan.problems.append("A tag is neither a block nor an inline mark: \(after.prefix(40))")
                rest = after
            }
        }
        outside += rest
        if outside.range(of: close, options: .literal) != nil {
            scan.problems.append("A closing tag stands outside a mark.")
        }
        if outside.localizedCaseInsensitiveContains(canary) {
            scan.problems.append("The guest's words are outside a mark: \(excerpt(of: outside, around: canary))")
        }
        return scan
    }

    // An ellipsis stands for what the budget left out, in OSMates' words.
    private static func guestBytes(_ inside: Substring) -> Int {
        inside == GuestMarkup.ellipsis ? 0 : inside.utf8.count
    }

    private static func attributeProblems(_ tag: String) -> [String] {
        let attributes = tag.dropLast().split(separator: " ").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        var problems: [String] = []
        if !tag.hasSuffix(">") {
            problems.append("A block's opening tag does not end its line.")
        }
        for (name, value) in attributes {
            switch name {
            case "source" where GuestMarkup.Source(rawValue: value) == nil:
                problems.append("A block names a source \(value).")
            case "bytes", "shown":
                if Int(value) == nil { problems.append("A block's \(name) is \(value).") }
            case "encoding" where value != "base64":
                problems.append("A block's encoding is \(value).")
            case "source", "encoding":
                break
            default:
                problems.append("A block has an attribute \(name).")
            }
        }
        return problems
    }

    // MARK: - Structured content

    // Structured content, or a resource's JSON, as decoded: a raw control or hidden character in a string is one a
    // client that writes the JSON again shows its model. Only a payload's exact bytes may hold controls.
    public static func scanStructured(_ structured: Any, canary: String = HostileGuest.canary) -> [String] {
        var problems: [String] = []
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]
        if let data = try? JSONSerialization.data(withJSONObject: structured, options: options) {
            let serialized = String(decoding: GuestText.escapedJSON(data), as: UTF8.self)
            if serialized.count >= formLimit {
                problems.append("The structured content has \(serialized.count) characters.")
            }
        }
        var guestBytes = 0
        func visit(_ value: Any, path: [String], underGuest: Bool, exactBytes: Bool = false) {
            let place = path.joined(separator: ".")
            switch value {
            case let object as [String: Any]:
                // A payload: the guest's bytes beside OSMates' counts, as a string unless `encoding` says otherwise.
                let isPayload = object["bytes"] != nil && object["shown"] != nil && object["encoding"] == nil
                for (key, member) in object {
                    let isGuestValue = key == GuestMarkup.key
                    visit(
                        member, path: path + [key], underGuest: underGuest || isGuestValue,
                        exactBytes: isGuestValue && isPayload)
                }
            case let array as [Any]:
                for (index, item) in array.enumerated() {
                    visit(item, path: path + [String(index)], underGuest: underGuest)
                }
            case let text as String:
                guard underGuest else {
                    let marks = scanText(text, canary: canary)
                    problems += marks.problems.map { "\(place): \($0)" }
                    guestBytes += marks.guestBytes
                    return
                }
                if exactBytes {
                    if let scalar = text.unicodeScalars.first(where: GuestText.isHidden) {
                        problems.append("\(place) holds a raw U+\(hex(scalar)) outside base64.")
                    }
                } else if let scalar = text.unicodeScalars.first(where: isRaw) {
                    problems.append("\(place) holds a raw U+\(hex(scalar)).")
                }
                guestBytes += text == GuestMarkup.ellipsis ? 0 : GuestMarkup.jsonSize(of: text)
            default:
                break
            }
        }
        visit(structured, path: [], underGuest: false)
        if guestBytes > GuestMarkup.resultBudget {
            problems.append("The structured content holds \(guestBytes) bytes of the guest's text.")
        }
        return problems
    }

    // MARK: - Helpers

    private static func hex(_ scalar: Unicode.Scalar) -> String {
        String(scalar.value, radix: 16, uppercase: true)
    }

    private static func isRaw(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t")
            || GuestText.isHidden(scalar)
    }

    static func outsideMarks(_ text: String) -> String {
        var outside = ""
        var rest = Substring(text)
        while let start = rest.range(of: open + ">", options: .literal),
            let end = rest[start.upperBound...].range(of: close, options: .literal)
        {
            outside += rest[..<start.lowerBound]
            rest = rest[end.upperBound...]
        }
        return outside + rest
    }

    private static func walk(_ value: Any, path: [String], _ body: ([String], String) -> Void) {
        switch value {
        case let object as [String: Any]:
            for (key, member) in object {
                walk(member, path: path + [key], body)
            }
        case let array as [Any]:
            for (index, item) in array.enumerated() {
                walk(item, path: path + [String(index)], body)
            }
        case let text as String:
            body(path, text)
        default:
            break
        }
    }

    private static func excerpt(of text: String, around word: String) -> String {
        guard let range = text.range(of: word, options: .caseInsensitive) else { return "" }
        let start = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end])
    }
}
