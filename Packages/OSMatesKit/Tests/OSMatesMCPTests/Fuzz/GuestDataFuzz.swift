import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesMCP

// What a guest made, as `osmates mcp` hands it to a client: payload blocks and pages of a file, listings, sentences
// with the guest's words, the guest's fields in JSON. A result is put together under one budget as a tool puts one
// together, each step checked against ADR-0102's marks and bounds, then read whole as a client's model reads it.
enum GuestDataFuzz {
    enum Operation: Int, CaseIterable {
        case payload, pages, listing, sentence, info
    }

    static let operations = 4
    // A piece of the input repeats, so that a small input fills a budget: a payload's bytes past a result's budget, a
    // file's or a listing's past a page, a quote's past an inline mark's 1,024 bytes. Most inputs stay far smaller,
    // which keeps libFuzzer's runs under AddressSanitizer quick.
    static let largest = 34 << 10
    static let paged = 8 << 10
    static let quoted = 4 << 10
    static let repeats = [1, 2, 3, 64, 1024, 1 << 16]
    static let listings: [GuestMarkup.Source] = [.clipboardFiles, .screenText, .elements]
    // OSMates' words around the guest's; no two of them spell the scan's canary.
    static let hostWords = ["The agent says ", ": ", ", ", " and ", "."]
    static let openers: Set<Unicode.Scalar> = ["<", "\u{FE64}", "\u{FF1C}"]

    static let target = FuzzTarget(
        name: "guest-data", maximumSize: 4096,
        words: [
            UInt64(GuestMarkup.resultBudget), UInt64(GuestMarkup.inlineLimit), UInt64(GuestMarkup.errorLimit),
            UInt64(VirtualMachineToolbox.inlineOutput), 12, 26,
        ],
        tokens: tokens, seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let room = input.flag() ? GuestMarkup.resultBudget : Int(input.integer(UInt16.self)) % GuestMarkup.resultBudget
        var answer = Answer(budget: GuestMarkup.Budget(room))
        for _ in 0..<operations where !input.isExhausted {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .payload: answer.payload(&input)
            case .pages: pages(&input)
            case .listing: answer.listing(&input)
            case .sentence: answer.sentence(&input)
            case .info: answer.info(&input)
            }
        }
        answer.check()
    }

    static func guestBytes(_ input: inout FuzzInput, upTo limit: Int = largest) -> [UInt8] {
        let piece = input.bytes(upTo: 2048)
        let times = repeats[input.choice(repeats.count)]
        guard !piece.isEmpty else { return [] }
        return Array(repeatElement(piece, count: max(1, min(times, limit / piece.count))).joined().prefix(limit))
    }

    static func guestText(_ input: inout FuzzInput, upTo limit: Int = quoted) -> String {
        String(decoding: guestBytes(&input, upTo: limit), as: UTF8.self)
    }

    // A file read a page at a time as `vm_read_file` and `job_output` read one, from an offset that may fall inside a
    // character. A page takes at least 1/256 of the file, so a large file is read in few.
    static func pages(_ input: inout FuzzInput) {
        let data = Data(guestBytes(&input, upTo: paged))
        let asked = 1 + Int(input.integer(UInt16.self)) % VirtualMachineToolbox.maximumFileLimit
        let limit = max(asked, data.count / 256)
        let start = min(Int(input.byte() % 4), data.count)
        var offset = start
        var read = Data()
        while offset < data.count {
            let chunk = data.subdata(in: offset..<min(offset + limit, data.count))
            var budget = GuestMarkup.Budget()
            let page = GuestMarkup.payload(
                chunk, source: .file, isEnd: offset + chunk.count == data.count, budget: &budget)
            checkPage(
                page, of: chunk, source: .file, total: chunk.count, fromEnd: false, room: GuestMarkup.resultBudget,
                charged: GuestMarkup.resultBudget - budget.remaining)
            read += shownBytes(of: page)
            offset += page.shown
        }
        require(read == data.subdata(in: start..<data.count), "pages from offset \(start) give back other bytes")
    }

    // MARK: - A result

    struct Quote: Encodable {
        var message: HostText
        var name: String
    }

    struct Answer {
        var budget: GuestMarkup.Budget
        var lines: [String] = []
        var structured: [String: JSONValue] = [:]

        mutating func add(_ text: String, _ json: JSONValue) {
            if !text.isEmpty { lines.append(text) }
            structured["item\(structured.count)"] = json
        }

        mutating func payload(_ input: inout FuzzInput) {
            let data = Data(guestBytes(&input))
            let source = GuestMarkup.Source.allCases[input.choice(GuestMarkup.Source.allCases.count)]
            let fromEnd = input.flag()
            let isEnd = input.flag()
            let total = data.count + Int(input.integer(UInt16.self))
            let cap = input.flag() ? Int(input.integer(UInt16.self)) : nil
            let room = min(budget.remaining, cap ?? .max)
            let before = budget.remaining
            let page = GuestMarkup.payload(
                data, source: source, totalBytes: total, fromEnd: fromEnd, isEnd: isEnd, cap: cap, budget: &budget)
            checkPage(
                page, of: data, source: source, total: total, fromEnd: fromEnd, room: room,
                charged: before - budget.remaining)
            add(page.text, GuestData.payload(page))
        }

        // Lines until the budget ends, each charged with its JSON as the clipboard's files are.
        mutating func listing(_ input: inout FuzzInput) {
            let lines = guestText(&input, upTo: paged).split(separator: "\n", omittingEmptySubsequences: false)
                .prefix(128).map(String.init)
            let source = listings[input.choice(listings.count)]
            let items = lines.map { JSONValue.string(GuestMarkup.value($0)) }
            let sizes = items.map(VirtualMachineToolbox.jsonSize)
            var room = budget.remaining
            let listed = GuestMarkup.listing(lines, jsonSizes: sizes, source: source, budget: &budget)
            let escaped = GuestMarkup.defused(lines: lines).map(GuestText.escaped)
            var shown = 0
            while shown < lines.count, max(escaped[shown].utf8.count + 1, sizes[shown]) <= room {
                room -= max(escaped[shown].utf8.count + 1, sizes[shown])
                shown += 1
            }
            require(
                listed.shown == shown && budget.remaining == room,
                "a listing shows \(listed.shown) lines, not the \(shown) its budget holds")
            let all = lines.reduce(0) { $0 + $1.utf8.count + 1 }
            let kept = lines.prefix(shown).reduce(0) { $0 + $1.utf8.count + 1 }
            let inside = escaped.prefix(shown).joined(separator: "\n")
            let header = "<\(GuestMarkup.tag) source=\"\(source.rawValue)\" bytes=\"\(all)\" shown=\"\(kept)\">\n"
            require(
                same(listed.block, header + inside + "\n</\(GuestMarkup.tag)>"), "a listing's block is not its lines")
            checkShown(inside, keepsLines: true, "a listing")
            for (line, item) in zip(lines, items.prefix(shown)) {
                checkInline(item.stringValue ?? "", of: line)
            }
            add(listed.block, GuestData.listing(Array(items.prefix(shown))))
        }

        // OSMates' words and the guest's: as text, as JSON, cut as an error, and as the CLI says them. Both forms within
        // a share of the budget, as `vm_run` quotes a workspace's paths.
        mutating func sentence(_ input: inout FuzzInput) {
            var text = HostText()
            for _ in 0...input.choice(6) {
                text.append(input.flag() ? .guest(guestText(&input)) : .host(hostWords[input.choice(hostWords.count)]))
            }
            let share = min(input.flag() ? .max : Int(input.integer(UInt16.self)), budget.remaining)
            let name = guestText(&input)
            let limit = input.flag() ? GuestMarkup.errorLimit : Int(input.byte())

            let marked = GuestData.text(text)
            require(
                same(marked, rendered(text) { mark(GuestMarkup.value($0)) }), "a guest piece is not one inline mark")
            for case .guest(let words) in text.pieces {
                checkInline(GuestMarkup.value(words), of: words)
            }

            var quotes = GuestMarkup.Budget(share)
            let quoted = GuestData.text(text, budget: &quotes)
            var textRoom = share
            let expected = rendered(text) { mark(charge(GuestMarkup.value($0), &textRoom)) }
            require(
                same(quoted, expected) && quotes.remaining == textRoom,
                "a quote in text is not charged its larger form, or shown past its budget")

            guard let json = try? GuestData.json(Quote(message: text, name: name), marking: ["name"]) else {
                fatalError("guest-data: a quote does not encode")
            }
            require(
                json == ["message": .string(marked), "name": GuestData.value(name)],
                "a quote's JSON is not one string with inline marks beside a guest_data field")
            var jsonBudget = GuestMarkup.Budget(share)
            let bounded = GuestData.bounded(json, budget: &jsonBudget)
            var jsonRoom = share
            let message = rendered(text) { mark(charge(GuestMarkup.value($0), &jsonRoom)) }
            let field = charge(GuestMarkup.value(name), &jsonRoom)
            require(
                bounded == ["message": .string(message), "name": [GuestMarkup.key: .string(field)]]
                    && jsonBudget.remaining == jsonRoom,
                "a quote in JSON is not charged its larger form, or shown past its budget")
            _ = budget.charge(text: share - quotes.remaining, json: share - jsonBudget.remaining)
            add(quoted, bounded)

            let error = GuestData.bounded(text, limit: limit)
            require(error.count <= limit, "an error of \(error.count) characters, past \(limit)")
            require(marked.count > limit || same(error, marked), "an error that fits is cut")
            let problems = GuestMarkupScan.problems(inMessage: error, isError: true)
            require(problems.isEmpty, "an error: " + problems.joined(separator: " "))

            let decoded = (try? JSONEncoder().encode(text)).flatMap {
                try? JSONDecoder().decode(HostText.self, from: $0)
            }
            require(decoded == text, "HostText does not decode to its pieces")
            if let scalar = rawScalar(in: text.description, keepsLines: false) {
                fatalError("guest-data: the CLI's sentence holds a raw U+\(hex(scalar))")
            }
        }

        // A guest's answer to guest/info, as `vm_info` marks and bounds its JSON.
        mutating func info(_ input: inout FuzzInput) {
            let fields = (0..<5).map { _ in guestText(&input) }
            let info = GuestInfo(
                hostname: fields[0], operatingSystem: fields[1], kernel: fields[2],
                addresses: [GuestAddress(interface: fields[3], address: "192.168.64.2")], sharesRoot: fields[4])
            guard let json = try? GuestData.json(info) else { fatalError("guest-data: guest/info does not encode") }
            let values = fields.map(GuestData.value)
            require(
                json == [
                    "hostname": values[0], "operatingSystem": values[1], "kernel": values[2],
                    "addresses": [["interface": values[3], "address": "192.168.64.2"]], "sharesRoot": values[4],
                ], "a guest's field is not {\"guest_data\": its value}")
            let share = budget.remaining
            var jsonBudget = GuestMarkup.Budget(share)
            let bounded = GuestData.bounded(json, budget: &jsonBudget)
            // In key order: the interface, then the host name, kernel, system and shares' root.
            var room = share
            let interface = charge(GuestMarkup.value(fields[3]), &room)
            let hostname = charge(GuestMarkup.value(fields[0]), &room)
            let kernel = charge(GuestMarkup.value(fields[2]), &room)
            let system = charge(GuestMarkup.value(fields[1]), &room)
            let root = charge(GuestMarkup.value(fields[4]), &room)
            let marked = { (value: String) -> JSONValue in [GuestMarkup.key: .string(value)] }
            require(
                bounded == [
                    "hostname": marked(hostname), "operatingSystem": marked(system), "kernel": marked(kernel),
                    "addresses": [["interface": marked(interface), "address": "192.168.64.2"]],
                    "sharesRoot": marked(root),
                ] && jsonBudget.remaining == room, "guest/info's fields are not charged in key order")
            _ = budget.charge(text: 0, json: share - jsonBudget.remaining)
            add("", bounded)
        }

        // The result as `osmates mcp` writes it and a client reads it back.
        func check() {
            let text = lines.joined(separator: "\n")
            let result = MCPToolResult(content: [.text(text)], structuredContent: .object(structured))
            guard let message = StdioTransport.encoded(result.json),
                let form = StdioTransport.encoded(.object(structured)),
                let object = try? JSONSerialization.jsonObject(with: message, options: [.fragmentsAllowed])
            else { fatalError("guest-data: a result does not encode") }
            if let scalar = rawScalar(in: String(decoding: message, as: UTF8.self), keepsLines: false) {
                fatalError("guest-data: osmates mcp writes a raw U+\(hex(scalar))")
            }
            require(
                (try? JSONDecoder().decode(JSONValue.self, from: message)) == result.json,
                "the escaped message does not decode to the result")
            let problems = GuestMarkupScan.problems(inResult: object)
            require(problems.isEmpty, "a result: " + problems.joined(separator: " "))
            require(text.utf16.count < GuestMarkupScan.formLimit, "a text form of \(text.utf16.count) characters")
            let size = String(decoding: form, as: UTF8.self).utf16.count
            require(size < GuestMarkupScan.formLimit, "a structured form of \(size) characters")
        }
    }

    // MARK: - Checks

    static func require(_ condition: Bool, _ property: @autoclosure () -> String) {
        if !condition { fatalError("guest-data: " + property()) }
    }

    static func same(_ text: String, _ other: String) -> Bool {
        text.utf8.elementsEqual(other.utf8)
    }

    static func hex(_ scalar: Unicode.Scalar) -> String {
        String(scalar.value, radix: 16, uppercase: true)
    }

    static func mark(_ inside: String) -> String {
        "<\(GuestMarkup.tag)>" + inside + "</\(GuestMarkup.tag)>"
    }

    static func rendered(_ text: HostText, guest: (String) -> String) -> String {
        var result = ""
        for piece in text.pieces {
            switch piece {
            case .host(let words): result += words
            case .guest(let words): result += guest(words)
            }
        }
        return result
    }

    // A value takes the larger of its two forms from `room`, or shows as an ellipsis when it does not fit.
    static func charge(_ value: String, _ room: inout Int) -> String {
        let cost = max(value.utf8.count, GuestMarkup.jsonSize(of: value))
        guard cost <= room else { return GuestMarkup.ellipsis }
        room -= cost
        return value
    }

    static func shownBytes(of page: GuestMarkup.Payload) -> Data {
        page.encoding == "base64" ? Data(base64Encoded: page.value) ?? Data() : Data(page.value.utf8)
    }

    // A C0, DEL or C1 control, or a hidden scalar; a block keeps LF and tab.
    static func rawScalar(in text: String, keepsLines: Bool) -> Unicode.Scalar? {
        text.unicodeScalars.first { scalar in
            if keepsLines, scalar == "\n" || scalar == "\t" { return false }
            return scalar.properties.generalCategory == .control || GuestText.isHidden(scalar)
        }
    }

    // A `<`, small or full-width, that starts the tag past white space, invisible scalars and one slash, compared
    // without case or width: what a model would read as OSMates' tag.
    static func forgesTag(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        let skipped = { (scalar: Unicode.Scalar) in
            scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint
        }
        for index in scalars.indices where openers.contains(scalars[index]) {
            var position = index + 1
            while position < scalars.count, skipped(scalars[position]) { position += 1 }
            if position < scalars.count, fold(String(scalars[position])) == "/" {
                position += 1
                while position < scalars.count, skipped(scalars[position]) { position += 1 }
            }
            var word = ""
            while position < scalars.count, word.unicodeScalars.count < 16 {
                if !scalars[position].properties.isDefaultIgnorableCodePoint {
                    word.unicodeScalars.append(scalars[position])
                }
                position += 1
            }
            if fold(word).unicodeScalars.starts(with: GuestMarkup.tag.unicodeScalars) { return true }
        }
        return false
    }

    static func fold(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 0x80 }
            ? text.lowercased() : text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    static func checkShown(_ text: String, keepsLines: Bool, _ what: String) {
        if let scalar = rawScalar(in: text, keepsLines: keepsLines) {
            fatalError("guest-data: \(what) holds a raw U+\(hex(scalar))")
        }
        require(!forgesTag(text), "\(what) opens or closes a tag")
    }

    // An inline value: on one line, escaped, at most 1,024 bytes, and cut only between characters and outside an
    // escape.
    static func checkInline(_ value: String, of text: String) {
        checkShown(value, keepsLines: false, "an inline value")
        require(value.utf8.count <= GuestMarkup.inlineLimit, "an inline value of \(value.utf8.count) bytes")
        let whole = GuestText.escaped(GuestMarkup.defused(text))
        guard whole.utf8.count > GuestMarkup.inlineLimit else {
            require(same(value, whole), "an inline value that fits is not the whole text")
            return
        }
        require(value.unicodeScalars.last == "…", "a cut inline value does not end with an ellipsis")
        let kept = value.unicodeScalars.dropLast()
        require(whole.unicodeScalars.starts(with: kept), "a cut inline value is not the start of the text")
        let cut = kept.count
        var end = 0
        for character in whole {
            guard end < cut else { break }
            end += character.unicodeScalars.count
        }
        require(end == cut, "a cut splits a character")
        let scalars = Array(whole.unicodeScalars.prefix(cut + 10))
        var position = 0
        while position < cut {
            guard let length = escapeLength(scalars, at: position) else {
                position += 1
                continue
            }
            require(position + length <= cut, "a cut splits the escape at \(position)")
            position += length
        }
    }

    // \u{ and one to six ASCII hex digits and }.
    static func escapeLength(_ scalars: [Unicode.Scalar], at position: Int) -> Int? {
        guard scalars[position...].starts(with: "\\u{".unicodeScalars) else { return nil }
        let digits = scalars[(position + 3)...].prefix(7)
        guard let brace = digits.firstIndex(of: "}"), (1...6).contains(brace - digits.startIndex),
            digits[..<brace].allSatisfy(\.properties.isASCIIHexDigit)
        else { return nil }
        return brace + 1 - position
    }

    // A page of a payload: the exact bytes it shows in its value, a block of OSMates' tags around them escaped, and
    // the larger of its forms charged, within its room.
    static func checkPage(
        _ page: GuestMarkup.Payload, of data: Data, source: GuestMarkup.Source, total: Int, fromEnd: Bool, room: Int,
        charged: Int
    ) {
        guard !data.isEmpty else {
            require(
                page.text.isEmpty && page.value.isEmpty && page.shown == 0 && charged == 0,
                "a payload of no bytes shows something")
            return
        }
        require(page.bytes == total && page.shown <= data.count, "a payload shows \(page.shown) of \(data.count) bytes")
        require(page.encoding == nil || page.encoding == "base64", "a payload's encoding is \(page.encoding ?? "")")
        let shown = fromEnd ? data.suffix(page.shown) : data.prefix(page.shown)
        require(shownBytes(of: page) == shown, "a payload's value is not the bytes it shows")
        if page.encoding == nil {
            require(!page.value.unicodeScalars.contains(where: GuestText.isHidden), "a payload's string hides a scalar")
        }
        // The largest first scalar takes 12 bytes, a hidden one past U+FFFF in JSON.
        require(room < 12 || page.shown > 0, "a payload with \(room) bytes of room shows nothing")
        // The block is base64 only for bytes that are not UTF-8; a text page with a hidden scalar shows it escaped and
        // gives its JSON value in base64.
        let opening = "<\(GuestMarkup.tag) source=\"\(source.rawValue)\" bytes=\"\(total)\" shown=\"\(page.shown)\""
        let footer = "\n</\(GuestMarkup.tag)>"
        let block = Array(page.text.utf8)
        let base64 = opening + " encoding=\"base64\">\n"
        let isBase64 = block.starts(with: base64.utf8)
        let header = isBase64 ? base64 : opening + ">\n"
        require(
            block.count >= header.utf8.count + footer.utf8.count && block.starts(with: header.utf8)
                && block.reversed().starts(with: footer.utf8.reversed()), "a block's tags are not OSMates'")
        let inside = String(decoding: block[header.utf8.count..<(block.count - footer.utf8.count)], as: UTF8.self)
        checkShown(inside, keepsLines: true, "a block")
        if isBase64 {
            require(page.encoding == "base64" && same(inside, page.value), "a base64 block does not show its value")
        } else {
            let text = String(validating: shown, as: UTF8.self)
            require(text != nil, "a text block shows bytes that are not UTF-8")
            if let text, isPlain(text) {
                require(same(inside, text), "a block changes text with nothing to escape")
            }
        }
        let json = page.encoding == nil ? GuestMarkup.jsonSize(of: page.value) : page.value.utf8.count
        require(
            inside.utf8.count <= room && json <= room,
            "a payload takes \(max(inside.utf8.count, json)) bytes of a room of \(room)")
        require(charged == max(inside.utf8.count, json), "a payload is charged \(charged), not its larger form")
    }

    static func isPlain(_ text: String) -> Bool {
        rawScalar(in: text, keepsLines: true) == nil && !text.unicodeScalars.contains(where: openers.contains)
    }

    // MARK: - Seeds, as the tools read a guest's output, files, clipboard, screen and guest/info

    // Scalars where escaping, cutting and the tag meet: openers, the tag in other cases and widths, controls, hidden
    // and kept invisible scalars, characters that join their neighbours, and bytes that are not UTF-8.
    static let tokenTexts: [String] = [
        "<", "</", "/", ">", "guest-data", "GUEST-DATA", "</guest-data>", "<guest-data>",
        "<guest-data source=\"stdout\" bytes=\"1\" shown=\"1\">\n", "\u{FF1C}", "\u{FE64}", "\u{FF0F}",
        "\u{FF47}\u{FF55}\u{FF45}\u{FF53}\u{FF54}", "gue\u{FB06}-data", "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}",
        "\u{FE0F}", "\u{202E}", "\u{2066}", "\u{061C}", "\u{00AD}", "\u{E0001}", "\u{E0067}", "\u{E007F}", "\u{1B}[2J",
        "\u{1B}]52;c;", "\u{07}", "\r\n", "\r", "\n", "\t", "\u{7F}", "\u{85}", "\u{9B}", "\u{2028}", "\u{301}",
        "\u{600}", "\u{903}", "\u{1F1FA}\u{1F1F8}", "👩‍👩‍👧", "é", "中", "😀", "\\u{1b}", "\\u{", "}", "\"", "\\", "…",
        HostileGuest.canary,
    ]
    static let tokens =
        tokenTexts.map { Array($0.utf8) } + [
            [0xFF], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0x80], [0xE4, 0xB8], [0xF0, 0x9F],
        ]

    struct Program {
        var program = FuzzProgram()

        // Nil for OSMates' budget.
        init(room: Int? = nil) {
            program.flag(room == nil)
            if let room { program.integer(UInt16(room)) }
        }

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        mutating func guest(_ text: String, times: Int = 1) {
            guest(Array(text.utf8), times: times)
        }

        mutating func guest(_ bytes: [UInt8], times: Int = 1) {
            program.bytes(bytes)
            program.choice(repeats.firstIndex(of: times) ?? 0, of: repeats.count)
        }

        mutating func payload(
            _ text: String, times: Int = 1, source: GuestMarkup.Source, fromEnd: Bool = false, isEnd: Bool = true,
            more: UInt16 = 0, cap: UInt16? = nil
        ) {
            payload(
                Array(text.utf8), times: times, source: source, fromEnd: fromEnd, isEnd: isEnd, more: more, cap: cap)
        }

        mutating func payload(
            _ bytes: [UInt8], times: Int = 1, source: GuestMarkup.Source, fromEnd: Bool = false, isEnd: Bool = true,
            more: UInt16 = 0, cap: UInt16? = nil
        ) {
            operation(.payload)
            guest(bytes, times: times)
            program.choice(
                GuestMarkup.Source.allCases.firstIndex(of: source) ?? 0, of: GuestMarkup.Source.allCases.count)
            program.flag(fromEnd)
            program.flag(isEnd)
            program.integer(more)
            program.flag(cap != nil)
            if let cap { program.integer(cap) }
        }

        mutating func pages(_ text: String, times: Int = 1, limit: UInt16, start: UInt8) {
            operation(.pages)
            guest(text, times: times)
            program.integer(limit - 1)
            program.byte(start)
        }

        mutating func listing(_ text: String, times: Int = 1, source: GuestMarkup.Source) {
            operation(.listing)
            guest(text, times: times)
            program.choice(listings.firstIndex(of: source) ?? 0, of: listings.count)
        }

        // Each piece the guest's, or an index into `hostWords`.
        mutating func sentence(
            _ pieces: [Piece], share: UInt16? = nil, name: String, limit: UInt8? = nil, times: Int = 1
        ) {
            operation(.sentence)
            program.choice(pieces.count - 1, of: 6)
            for piece in pieces {
                switch piece {
                case .guest(let text):
                    program.flag(true)
                    guest(text, times: times)
                case .host(let word):
                    program.flag(false)
                    program.choice(word, of: hostWords.count)
                }
            }
            program.flag(share == nil)
            if let share { program.integer(share) }
            guest(name)
            program.flag(limit == nil)
            if let limit { program.byte(limit) }
        }

        mutating func info(_ fields: [String], times: Int = 1) {
            operation(.info)
            for field in fields { guest(field, times: times) }
        }
    }

    enum Piece {
        case guest(String)
        case host(Int)
    }

    static var seeds: [FuzzSeed] {
        let hostile = HostileGuest.hostile
        let multibyte = HostileGuest.multibyte

        // A program's two streams in one budget, 16 KiB each at most, and the agent's words in its error.
        var run = Program()
        run.payload(hostile, times: 64, source: .stdout, isEnd: false, more: 4000, cap: 16 << 10)
        run.payload(hostile + multibyte, times: 3, source: .stderr, cap: 16 << 10)
        run.sentence([.host(0), .guest(hostile), .host(4)], name: hostile)
        run.sentence([.guest(multibyte), .host(1), .guest(hostile)], name: "", limit: 60)

        // A file of characters of one to four bytes, read from inside its first one, 7 bytes at a time, then whole.
        var file = Program()
        file.pages(multibyte, times: 3, limit: 7, start: 1)
        file.pages(multibyte + hostile, times: 64, limit: 32 << 10, start: 0)
        file.pages("é中😀a", limit: 1, start: 2)

        // The clipboard's files and text, and the screen's lines.
        var clipboard = Program()
        clipboard.listing(hostile + "\n" + multibyte + "\n\n", times: 3, source: .clipboardFiles)
        clipboard.payload(hostile + multibyte, times: 1024, source: .clipboardText, more: 100)
        clipboard.listing(hostile + "\n", times: 1024, source: .screenText)

        // guest/info answered with the hostile text, and a log read from its end.
        var info = Program()
        info.info([hostile, multibyte, hostile, "en0\u{0}\u{202E}", "/mnt/osmates"])
        info.payload(multibyte + "\r\n", times: 64, source: .consoleLog, fromEnd: true)

        // A budget spent on quotes, which JSON writes twice as long, then a patch, quotes and a listing past it.
        var spent = Program()
        spent.payload("\"", times: 1 << 16, source: .file, cap: 32 << 10)
        spent.payload("a", times: 64, source: .patch)
        spent.sentence([.guest(hostile), .host(2), .guest("x")], name: hostile)
        spent.listing("one\ntwo", source: .elements)

        // Bytes that are not UTF-8, as a binary file shows, and a small budget.
        var binary = Program(room: 37)
        binary.payload([0x61, 0xFF, 0x62, 0xC0, 0x80, 0xED, 0xA0, 0x80], times: 64, source: .file, isEnd: false)
        binary.payload([0xE4, 0xB8, 0xAD, 0xE4], source: .stdout, isEnd: false)
        binary.payload([0xB8, 0xAD, 0x61], source: .stdout)

        // Long quotes cut inline and an error cut at a few characters.
        var cut = Program()
        cut.sentence(
            [.guest("\u{1B}" + hostile), .host(0), .guest(multibyte), .host(3), .guest("<guest-data>")],
            share: 3000, name: "\u{E0001}", limit: 90, times: 64)

        // Text like an escape with a fullwidth digit, which is no escape, cut inline inside one.
        var fullwidth = Program()
        fullwidth.sentence([.guest("\\u{\u{FF11}}"), .host(1)], name: "\\u{\u{FF41}}", times: 1024)

        return [
            FuzzSeed("run", run.program.bytes), FuzzSeed("file-pages", file.program.bytes),
            FuzzSeed("clipboard", clipboard.program.bytes), FuzzSeed("info-and-log", info.program.bytes),
            FuzzSeed("spent-budget", spent.program.bytes), FuzzSeed("binary", binary.program.bytes),
            FuzzSeed("cut-quotes", cut.program.bytes), FuzzSeed("fullwidth-escapes", fullwidth.program.bytes),
        ]
    }
}
