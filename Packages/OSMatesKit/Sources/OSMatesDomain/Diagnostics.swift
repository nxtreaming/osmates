import Foundation

// What the person turns on or off before anything is read (ADR-0100 point 3).
public enum DiagnosticsPart: String, Codable, CaseIterable, Comparable, Hashable, Sendable {
    case logs
    case reports
    case panics
    case machines
    case guest
    case audit

    public var isOnByDefault: Bool { self != .audit }

    public static var standard: Set<DiagnosticsPart> { Set(allCases.filter(\.isOnByDefault)) }

    public static func < (lhs: DiagnosticsPart, rhs: DiagnosticsPart) -> Bool {
        (allCases.firstIndex(of: lhs) ?? 0) < (allCases.firstIndex(of: rhs) ?? 0)
    }
}

// The same request over the same sources gives the same archive, whichever client asks (ADR-0100 point 1).
public struct DiagnosticsRequest: Codable, Hashable, Sendable {
    public static let shortestWindow = Duration.seconds(3600)
    public static let longestWindow = Duration.seconds(7 * 24 * 3600)
    public static let standardWindow = Duration.seconds(24 * 3600)
    public static let windows: [Duration] = [
        .seconds(3600), .seconds(6 * 3600), standardWindow, .seconds(3 * 24 * 3600), longestWindow,
    ]

    public var machine: String?
    public var window: Duration
    public var parts: Set<DiagnosticsPart>
    public var hidesPersonalDetails: Bool
    public var date: Date
    public var timeZone: TimeZone

    public init(
        machine: String?, window: Duration = standardWindow, parts: Set<DiagnosticsPart> = DiagnosticsPart.standard,
        hidesPersonalDetails: Bool = true, date: Date, timeZone: TimeZone
    ) throws {
        guard (Self.shortestWindow...Self.longestWindow).contains(window) else {
            throw DiagnosticsRequestError.window(window)
        }
        self.machine = machine.flatMap { $0.isEmpty ? nil : $0 }
        self.window = window
        self.parts = self.machine == nil ? parts.subtracting([.guest]) : parts
        self.hidesPersonalDetails = hidesPersonalDetails
        // Whole milliseconds, as the archive's JSON writes them.
        self.date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded(.down) / 1000)
        self.timeZone = timeZone
    }

    public var start: Date {
        date.addingTimeInterval(-window.timeInterval)
    }

    // OSMates-Diagnostics-2026-10-28-140312, the request's time in its zone.
    public var folderName: String {
        "OSMates-Diagnostics-" + Self.stamp(date, in: timeZone)
    }

    public var fileName: String {
        folderName + ".zip"
    }

    public static func stamp(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: date)
    }

    private enum CodingKeys: String, CodingKey {
        case machine, windowSeconds, parts, hidesPersonalDetails, date, timeZone
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let seconds = try container.decode(Int64.self, forKey: .windowSeconds)
        guard let zone = TimeZone(identifier: try container.decode(String.self, forKey: .timeZone)) else {
            throw DecodingError.dataCorruptedError(
                forKey: .timeZone, in: container, debugDescription: "an unknown time zone")
        }
        try self.init(
            machine: try container.decodeIfPresent(String.self, forKey: .machine), window: .seconds(seconds),
            parts: Set(try container.decode([DiagnosticsPart].self, forKey: .parts)),
            hidesPersonalDetails: try container.decode(Bool.self, forKey: .hidesPersonalDetails),
            date: try container.decode(Date.self, forKey: .date), timeZone: zone)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(machine, forKey: .machine)
        try container.encode(window.components.seconds, forKey: .windowSeconds)
        try container.encode(parts.sorted(), forKey: .parts)
        try container.encode(hidesPersonalDetails, forKey: .hidesPersonalDetails)
        try container.encode(date, forKey: .date)
        try container.encode(timeZone.identifier, forKey: .timeZone)
    }
}

public enum DiagnosticsRequestError: Error, Hashable, Sendable, CustomStringConvertible {
    case window(Duration)

    public var description: String {
        switch self {
        case .window: "Diagnostics take logs of 1 hour to 7 days."
        }
    }
}

extension Duration {
    public var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

// Whether osmatesd answered `status` in time, and why not (ADR-0100 point 13).
public enum DaemonAnswer: Hashable, Sendable, CustomStringConvertible {
    case answered(version: String)
    case notAnswering(String)

    public var answered: Bool {
        if case .answered = self { true } else { false }
    }

    public var description: String {
        switch self {
        case .answered(let version): "answered, \(version)"
        case .notAnswering(let reason): "did not answer: \(reason)"
        }
    }
}

// What the sheet and `--list` show before anything is read.
public struct DiagnosticsPlan: Hashable, Sendable {
    public struct Row: Hashable, Sendable, Codable {
        public var part: DiagnosticsPart
        public var isAvailable: Bool
        public var detail: String
        public var reason: String?

        public init(part: DiagnosticsPart, isAvailable: Bool, detail: String, reason: String? = nil) {
            self.part = part
            self.isAvailable = isAvailable
            self.detail = detail
            self.reason = reason
        }
    }

    public struct Machine: Hashable, Sendable, Identifiable {
        public var id: VirtualMachineID
        public var name: String
        public var runs: Bool

        public init(id: VirtualMachineID, name: String, runs: Bool) {
            self.id = id
            self.name = name
            self.runs = runs
        }
    }

    public var rows: [Row]
    public var machines: [Machine]
    public var osmatesd: DaemonAnswer
    // Without osmatesd the names of machines and guests are not known, so hiding cannot take them out.
    public var namesKnown: Bool

    public init(rows: [Row], machines: [Machine], osmatesd: DaemonAnswer, namesKnown: Bool) {
        self.rows = rows
        self.machines = machines
        self.osmatesd = osmatesd
        self.namesKnown = namesKnown
    }

    public func row(_ part: DiagnosticsPart) -> Row? {
        rows.first { $0.part == part }
    }
}

// One file of the archive: text only, by type (ADR-0100 point 10).
public struct DiagnosticsEntry: Hashable, Sendable {
    public enum Kind: Sendable {
        // .log and .txt: a line that looks like an image is replaced.
        case lines
        // .jsonl: a line that looks like an image becomes {"leftOut": …}.
        case jsonLines
        // .json and .ips: strings were checked before encoding, so a match left is refused.
        case json
    }

    public var path: String
    public var part: DiagnosticsPart?
    public var about: String
    public var text: String
    // Why the entry was cut, if it was.
    public var cut: String?

    public init(path: String, part: DiagnosticsPart?, about: String, text: String, cut: String? = nil) {
        self.path = path
        self.part = part
        self.about = about
        self.text = text
        self.cut = cut
    }

    public var kind: Kind {
        if path.hasSuffix(".jsonl") { return .jsonLines }
        if path.hasSuffix(".json") || path.hasSuffix(".ips") { return .json }
        return .lines
    }
}

public struct DiagnosticsLeftOut: Codable, Hashable, Sendable, CustomStringConvertible {
    public var what: String
    public var why: String

    public init(_ what: String, why: String) {
        self.what = what
        self.why = why
    }

    public var description: String { "\(what): \(why)" }
}

// manifest.json, the archive's first entry.
public struct DiagnosticsManifest: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var path: String
        public var part: DiagnosticsPart?
        public var bytes: Int
        public var about: String
        public var cut: String?

        public init(path: String, part: DiagnosticsPart?, bytes: Int, about: String, cut: String?) {
            self.path = path
            self.part = part
            self.bytes = bytes
            self.about = about
            self.cut = cut
        }
    }

    public static let format = 1

    // ADR-0100 point 9.
    public static let never = [
        "images of any kind: thumbnails, snapshot screens, screenshots, frames, clipboard images, recordings",
        "disk images, saved memory, TPM state, NVRAM, firmware, cloud-init seeds, user-data, answer discs",
        "clipboard, typed or pasted text, workspace and share contents, copied files",
        "output of guest programs beyond the guest logs",
        "job summaries and progress, and failure text of jobs whose requests can carry a secret",
        "SSH keys, tokens, passwords, Keychain items, proxy credentials",
        "sound",
        "egress records",
    ]

    public var format: Int
    public var created: Date
    public var osmates: String
    public var request: DiagnosticsRequest
    public var osmatesd: String
    // The unified log has every entry from then on; nil when it was read whole or not at all.
    public var logsWholeSince: Date?
    public var entries: [Entry]
    public var leftOut: [DiagnosticsLeftOut]
    // Lines or strings that looked like an image, by format.
    public var replaced: [String: Int]
    public var redacted: [String: Int]
    public var namesKnown: Bool
    public var never: [String]

    public init(
        created: Date, osmates: String, request: DiagnosticsRequest, osmatesd: String, logsWholeSince: Date?,
        entries: [Entry], leftOut: [DiagnosticsLeftOut], replaced: [String: Int], redacted: [String: Int],
        namesKnown: Bool
    ) {
        format = Self.format
        self.created = created
        self.osmates = osmates
        self.request = request
        self.osmatesd = osmatesd
        self.logsWholeSince = logsWholeSince
        self.entries = entries
        self.leftOut = leftOut
        self.replaced = replaced
        self.redacted = redacted
        self.namesKnown = namesKnown
        never = Self.never
    }
}

// What `osmates diagnostics --json` prints and the sheet shows once it is saved.
public struct DiagnosticsResult: Codable, Hashable, Sendable {
    public var fileName: String
    public var bytes: Int
    public var entries: [String]
    public var leftOut: [DiagnosticsLeftOut]
    public var osmatesd: String

    public init(fileName: String, bytes: Int, entries: [String], leftOut: [DiagnosticsLeftOut], osmatesd: String) {
        self.fileName = fileName
        self.bytes = bytes
        self.entries = entries
        self.leftOut = leftOut
        self.osmatesd = osmatesd
    }
}

public struct DiagnosticsOutcome: Sendable {
    public var archive: Data
    public var result: DiagnosticsResult

    public init(archive: Data, result: DiagnosticsResult) {
        self.archive = archive
        self.result = result
    }
}

public enum DiagnosticsStep: Hashable, Sendable, CustomStringConvertible {
    case askingDaemon
    case readingLog
    case readingReports
    case readingMachines
    case readingGuest(String)
    case readingAudit
    case writing

    public var description: String {
        switch self {
        case .askingDaemon: "Asking osmatesd"
        case .readingLog: "Reading OSMates' log"
        case .readingReports: "Reading reports"
        case .readingMachines: "Reading the machines"
        case .readingGuest(let machine): "Reading \(machine)'s guest logs"
        case .readingAudit: "Reading agent activity"
        case .writing: "Writing the archive"
        }
    }
}

// The Mac, for versions.json: never its serial number, hardware UUID or network names (ADR-0100 point 8).
public struct HostDescription: Encodable, Hashable, Sendable {
    public var model: String
    public var chip: String
    public var memory: UInt64
    public var performanceCores: Int
    public var efficiencyCores: Int
    public var macOS: String
    public var macOSBuild: String
    public var locale: String
    public var hypervisorSupport: Bool
    public var virtualizationVersion: String?
    public var isAdministrator: Bool

    public init(
        model: String, chip: String, memory: UInt64, performanceCores: Int, efficiencyCores: Int, macOS: String,
        macOSBuild: String, locale: String, hypervisorSupport: Bool, virtualizationVersion: String?,
        isAdministrator: Bool
    ) {
        self.model = model
        self.chip = chip
        self.memory = memory
        self.performanceCores = performanceCores
        self.efficiencyCores = efficiencyCores
        self.macOS = macOS
        self.macOSBuild = macOSBuild
        self.locale = locale
        self.hypervisorSupport = hypervisorSupport
        self.virtualizationVersion = virtualizationVersion
        self.isAdministrator = isAdministrator
    }
}

// The OSMates.app the client runs from: the app and the command line inside it read the same bundle.
public struct AppFacts: Hashable, Sendable {
    public var build: AppBuild?
    public var path: String
    // The Info.plist's OSMatesReleaseChannel; nil for none.
    public var channel: String?
    public var agents: [GuestAgentManifest.Entry]

    public init(build: AppBuild?, path: String, channel: String?, agents: [GuestAgentManifest.Entry]) {
        self.build = build
        self.path = path
        self.channel = channel
        self.agents = agents
    }

    public var version: String {
        build?.description ?? "an unknown build"
    }
}

// Text entries are escaped line by line, as guest text is: a console's ESC, BEL, NUL or lone CR shows as text.
public enum DiagnosticsText {
    public static func lines(_ text: String) -> String {
        split(text).map { GuestText.escaped(String($0)) }.joined(separator: "\n")
    }

    // At LF and CR LF, which a String holds as one character, and without a CR that ends a line.
    public static func split(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map {
            $0.hasSuffix("\r") ? $0.dropLast() : $0
        }
    }

    // The newest lines within `limit` bytes, cut at a line's start, or within a last line too long at a character's.
    public static func newest(_ text: String, limit: Int) -> (text: String, cut: Bool) {
        let bytes = text.utf8
        guard bytes.count > limit else { return (text, false) }
        var start = bytes.index(bytes.endIndex, offsetBy: -limit)
        while start < bytes.endIndex, bytes[start] & 0xC0 == 0x80 {
            start = bytes.index(after: start)
        }
        if let newline = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) {
            start = bytes.index(after: newline)
        }
        return (String(decoding: bytes[start...], as: UTF8.self), true)
    }
}

// JSON entries: every string passes `transform` in sorted key order before encoding, then sorted keys, slashes kept,
// and DEL, C1 and bidi controls as escapes.
public enum DiagnosticsJSON {
    public static func document<Value: Encodable>(_ value: Value, transform: (String) -> String) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(timestamp(date))
        }
        let object = try JSONSerialization.jsonObject(with: try encoder.encode(value), options: [.fragmentsAllowed])
        return try document(object: object, transform: transform)
    }

    public static func document(object: Any, transform: (String) -> String, pretty: Bool = true) throws -> String {
        let transformed = walk(object, transform)
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if pretty {
            options.insert(.prettyPrinted)
        }
        let data = try JSONSerialization.data(withJSONObject: transformed, options: options)
        return String(decoding: GuestText.escapedJSON(data), as: UTF8.self)
    }

    // 2026-10-28T07:06:08.200Z, to the nearest millisecond.
    public static func timestamp(_ date: Date) -> String {
        let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let (seconds, fraction) = milliseconds.quotientAndRemainder(dividingBy: 1000)
        let whole = Date(timeIntervalSince1970: TimeInterval(fraction < 0 ? seconds - 1 : seconds))
            .formatted(
                Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateTimeSeparator(.standard).time(
                    includingFractionalSeconds: false))
        return whole + String(format: ".%03dZ", fraction < 0 ? fraction + 1000 : fraction)
    }

    private static func walk(_ value: Any, _ transform: (String) -> String) -> Any {
        switch value {
        case let text as String:
            return transform(text)
        case let object as [String: Any]:
            var result: [String: Any] = [:]
            for key in object.keys.sorted() {
                result[key] = walk(object[key] as Any, transform)
            }
            return result
        case let array as [Any]:
            return array.map { walk($0, transform) }
        default:
            return value
        }
    }
}
