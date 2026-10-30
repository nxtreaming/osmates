import Foundation

// macOS's reports of OSMates' processes, reduced to what the archive keeps (ADR-0100 point 5). Apple documents the
// crash report's JSON; the panic's and the memory report's JSON on macOS and the resource report's header are a grey
// area: a report that does not parse, or no longer shows what selects it, is left out and named.
public enum DiagnosticReport {
    public static let ownNames: Set<String> = ["OSMates", "osmatesd", "osmates", "OSMatesWorker"]
    public static let ownIdentifier = "com.osmates.OSMates"
    public static let maximumResource = 1 << 20

    public enum Kind: String, Sendable, CaseIterable {
        case crash
        case resource
        case panic
        case memory

        // How many of the newest the archive keeps.
        public var newest: Int {
            switch self {
            case .crash: 20
            case .resource: 10
            case .panic, .memory: 5
            }
        }

        public var about: String {
            switch self {
            case .crash: "a crash report of an OSMates process, or of a service in its coalition"
            case .resource: "a resource report of an OSMates process, or of a service in its coalition"
            case .panic: "a panic of the Mac, with OSMates' processes only"
            case .memory: "a memory-pressure report, with the rows of OSMates' processes and their coalitions"
            }
        }
    }

    // A reduced report, encoded once the archive's redaction runs over it.
    public struct Reduced {
        public var kind: Kind
        public var name: String
        public var date: Date
        fileprivate var content: Content

        fileprivate enum Content {
            case headerAndBody([String: Any], [String: Any])
            case object([String: Any])
            case text(String, cut: Bool)
        }

        public var path: String { "reports/" + name }

        // `strings` takes each JSON string, `text` a text report whose lines are escaped.
        public func entry(strings: (String) -> String, text: (String) -> String) throws -> DiagnosticsEntry {
            switch content {
            case .headerAndBody(let header, let body):
                let first = try DiagnosticsJSON.document(object: header, transform: strings, pretty: false)
                let rest = try DiagnosticsJSON.document(object: body, transform: strings)
                return DiagnosticsEntry(path: path, part: kind.part, about: kind.about, text: first + "\n" + rest)
            case .object(let object):
                return DiagnosticsEntry(
                    path: path, part: kind.part, about: kind.about,
                    text: try DiagnosticsJSON.document(object: object, transform: strings))
            case .text(let report, let cut):
                return DiagnosticsEntry(
                    path: path, part: kind.part, about: kind.about, text: text(DiagnosticsText.lines(report)),
                    cut: cut ? "cut to its first MiB" : nil)
            }
        }
    }

    public enum Reduction {
        case reduced(Reduced)
        case notOurs
        case problem(String)
    }

    // MARK: - Crash reports (bug type 309)

    public static func crash(_ report: String, hidesPersonalDetails: Bool, timeZone: TimeZone) -> Reduction {
        let (header, parsed) = parse(report)
        guard let header, header["bug_type"] as? String != nil else { return .problem("its header has no bug_type") }
        guard header["bug_type"] as? String == "309" else { return .notOurs }
        guard var body = parsed else { return .problem("its body does not parse") }
        let process = body["procName"] as? String ?? ""
        let bundle = (body["bundleInfo"] as? [String: Any])?["CFBundleIdentifier"] as? String ?? ""
        let coalition = body["coalitionName"] as? String ?? ""
        guard ownNames.contains(process) || bundle.hasPrefix(ownIdentifier) || coalition.hasPrefix(ownIdentifier)
        else { return .notOurs }
        guard let date = date(header["timestamp"]) else { return .problem("its header has no timestamp") }
        if hidesPersonalDetails {
            body["crashReporterKey"] = nil
        }
        return .reduced(
            Reduced(
                kind: .crash, name: "crash-\(segment(process))-\(DiagnosticsRequest.stamp(date, in: timeZone)).ips",
                date: date, content: .headerAndBody(header, body)))
    }

    // MARK: - Panics (bug type 210)

    public static func panic(_ report: String, timeZone: TimeZone) -> Reduction {
        let (header, parsed) = parse(report)
        guard let header, let type = header["bug_type"] as? String else {
            return .problem("its header has no bug_type")
        }
        guard type == "210" else { return .notOurs }
        guard let body = parsed else { return .problem("its body does not parse") }
        guard let panicString = body["panicString"] as? String, let processes = body["processByPid"] as? [String: Any]
        else { return .problem("it has no panicString or processByPid") }
        guard let date = date(header["timestamp"]) else { return .problem("its header has no timestamp") }
        var reduced: [String: Any] = ["header": header, "panicString": panicString]
        for key in ["product", "build", "kernel", "otherString", "memoryStatus"] {
            reduced[key] = body[key]
        }
        reduced["processByPid"] = processes.filter { _, row in
            ((row as? [String: Any])?["procname"] as? String).map(ownNames.contains) ?? false
        }
        return .reduced(
            Reduced(
                kind: .panic, name: "panic-\(DiagnosticsRequest.stamp(date, in: timeZone)).json", date: date,
                content: .object(reduced)))
    }

    // MARK: - Memory-pressure reports (bug type 298)

    // A row is OSMates' by its name, or by the coalition of osmatesd or a worker, which launchd starts in coalitions of
    // their own. The app's and the command line's can be a shell's, with other programs in it.
    public static func memory(_ report: String, timeZone: TimeZone) -> Reduction {
        let (header, parsed) = parse(report)
        guard let header, let type = header["bug_type"] as? String else {
            return .problem("its header has no bug_type")
        }
        guard type == "298" else { return .notOurs }
        guard let body = parsed else { return .problem("its body does not parse") }
        guard let rows = body["processes"] as? [[String: Any]], let largest = body["largestProcess"] as? String else {
            return .problem("it has no processes or largestProcess")
        }
        let leaders: Set<String> = ["osmatesd", "OSMatesWorker"]
        let coalitions = Set(
            rows.filter { leaders.contains($0["name"] as? String ?? "") }.compactMap { $0["coalition"] as? Int })
        let isOurs = { (row: [String: Any]) in
            ownNames.contains(row["name"] as? String ?? "")
                || (row["coalition"] as? Int).map(coalitions.contains) ?? false
        }
        // Another program can have the largest process's name: the largest is the row of that name with most pages.
        let largestRow = rows.filter { $0["name"] as? String == largest }.max {
            ($0["rpages"] as? Int ?? 0) < ($1["rpages"] as? Int ?? 0)
        }
        let killed = rows.filter { $0["reason"] != nil || $0["killDelta"] != nil }
        guard largestRow.map(isOurs) == true || killed.contains(where: isOurs) else { return .notOurs }
        guard let date = date(header["timestamp"]) else { return .problem("its header has no timestamp") }
        var reduced: [String: Any] = [
            "header": header, "largestProcess": largest, "processes": rows.filter(isOurs),
        ]
        reduced["memoryStatus"] = body["memoryStatus"]
        return .reduced(
            Reduced(
                kind: .memory, name: "memory-\(DiagnosticsRequest.stamp(date, in: timeZone)).json", date: date,
                content: .object(reduced)))
    }

    // MARK: - Resource reports (.diag)

    // The header up to the blank line after `Event:` selects the report by its `Identifier:`, `Codesigning ID:` or
    // `Resource Coalition:`, osmatesd's having no `Identifier:` and at times a coalition by its number only. Other
    // `.diag` files, such as JSON reports, are not ours. The report goes in up to its first MiB, cut at a line's end;
    // `goesOn` says the file holds more than `report`, its first bytes.
    public static func resource(
        _ report: String, goesOn: Bool = false, hidesPersonalDetails: Bool, timeZone: TimeZone
    ) -> Reduction {
        var fields: [String: String] = [:]
        var sawEvent = false
        for line in report.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if sawEvent { break }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
            if fields[key] == nil {
                fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            if key == "Event" { sawEvent = true }
        }
        let identifiers = [fields["Identifier"], fields["Codesigning ID"]].compactMap(\.self)
        let coalition = fields["Resource Coalition"] ?? ""
        guard identifiers.contains(where: { $0.hasPrefix(ownIdentifier) }) || coalition.hasPrefix("\"" + ownIdentifier)
        else { return .notOurs }
        guard sawEvent, let command = fields["Command"] else { return .problem("its header has no Command or Event") }
        guard let date = resourceDate(fields["Date/Time"]) else { return .problem("its header has no Date/Time") }
        var text = report
        if hidesPersonalDetails {
            text = text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.hasPrefix("Beta Identifier:") }.joined(separator: "\n")
        }
        let (kept, cut) = firstLines(of: text, within: maximumResource, goesOn: goesOn)
        return .reduced(
            Reduced(
                kind: .resource,
                name: "resource-\(segment(command))-\(DiagnosticsRequest.stamp(date, in: timeZone)).txt", date: date,
                content: .text(kept, cut: cut)))
    }

    // MARK: - Parsing

    // An .ips is a JSON header line and a JSON body.
    private static func parse(_ report: String) -> ([String: Any]?, [String: Any]?) {
        let parts = report.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let object = { (text: Substring) in
            try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        }
        return (parts.first.flatMap(object), parts.count > 1 ? object(parts[1]) : nil)
    }

    // 2026-10-26 23:13:29.00 +0700
    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss.SSSS Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // 2026-10-25 09:32:55.022 +0700
    private static func resourceDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return formatter.date(from: text)
    }

    // A name segment the archive takes: its own characters, never the report file's name with the Mac's host name.
    static func segment(_ text: String) -> String {
        let kept = String(
            text.unicodeScalars.map { scalar -> Character in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
                    ? Character(scalar) : "-"
            }
        ).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return kept.isEmpty ? "unnamed" : String(kept.prefix(64))
    }

    static func firstLines(of text: String, within limit: Int, goesOn: Bool) -> (String, Bool) {
        let bytes = text.utf8
        guard goesOn || bytes.count > limit else { return (text, false) }
        var end = bytes.index(bytes.startIndex, offsetBy: min(limit, bytes.count))
        if let newline = bytes[..<end].lastIndex(of: UInt8(ascii: "\n")) {
            end = newline
        }
        return (String(decoding: bytes[..<end], as: UTF8.self) + "\n[cut: the report goes on past 1 MiB]", true)
    }
}

extension DiagnosticReport.Kind {
    public var part: DiagnosticsPart {
        switch self {
        case .crash, .resource: .reports
        case .panic, .memory: .panics
        }
    }
}
