import Foundation

// What the app sends osmates.com once the person turns a switch on: an envelope around one allow-listed summary, with
// a random id per report and no identifier of the Mac or the person (ADR-0126). The site checks what `check()` checks.
public enum ReportKind: String, Codable, Hashable, Sendable, CaseIterable {
    case crash, hang, usage
}

// The OSMates process a crash or a hang is about.
public enum ReportProcess: String, Codable, Hashable, Sendable, CaseIterable {
    case app, daemon, cli, worker, virtualization

    public static let workerCoalition = "com.osmates.OSMates.Worker"
    public static let virtualizationPrefix = "com.apple.Virtualization."

    private static let names: [String: ReportProcess] = [
        "OSMates": .app, "osmatesd": .daemon, "osmates": .cli, "OSMatesWorker": .worker,
    ]
    private static let bundles: [String: ReportProcess] = [
        "com.osmates.OSMates": .app, "com.osmates.OSMates.Daemon": .daemon, "com.osmates.OSMates.CLI": .cli,
        "com.osmates.OSMates.Worker": .worker,
    ]

    // A crash report's process by its name or bundle identifier, or a Virtualization service that a worker's coalition
    // holds (ADR-0126 point 3).
    public init?(processName: String, bundle: String, coalition: String) {
        if let own = Self.names[processName] ?? Self.bundles[bundle] {
            self = own
        } else if processName.hasPrefix(Self.virtualizationPrefix) || bundle.hasPrefix(Self.virtualizationPrefix),
            coalition == Self.workerCoalition
        {
            self = .virtualization
        } else {
            return nil
        }
    }

    // A hang's process, which MetricKit names by its bundle identifier (ADR-0126 point 5).
    public init?(bundleIdentifier: String) {
        switch Self.bundles[bundleIdentifier] {
        case .app?: self = .app
        case .worker?: self = .worker
        default: return nil
        }
    }

    // Its version is the app's; a Virtualization service keeps its own.
    public var isOurs: Bool { self != .virtualization }
}

// The Info.plist's OSMatesReleaseChannel: empty for a release, `beta` for a beta (ADR-0092).
public enum ReportChannel: String, Codable, Hashable, Sendable, CaseIterable {
    case release, beta

    public init(infoPlistValue: String?) {
        self = infoPlistValue == "beta" ? .beta : .release
    }
}

public struct ReportApp: Codable, Hashable, Sendable {
    public var version: String
    public var channel: ReportChannel

    public init(version: String, channel: ReportChannel) {
        self.version = version
        self.channel = channel
    }
}

// The Mac by its model code and macOS, as the report or HostFacts gives them.
public struct ReportMac: Codable, Hashable, Sendable {
    public var model: String
    public var macOS: String
    public var macOSBuild: String

    public init(model: String, macOS: String, macOSBuild: String) {
        self.model = model
        self.macOS = macOS
        self.macOSBuild = macOSBuild
    }

    public init(_ host: HostDescription) {
        self.init(model: host.model, macOS: host.macOS, macOSBuild: host.macOSBuild)
    }
}

public struct ReportEnvelope: Codable, Hashable, Sendable {
    public static let schema = 1

    public var schema: Int
    public var id: UUID
    public var kind: ReportKind
    public var app: ReportApp
    public var mac: ReportMac
    public var crash: CrashSummary?
    public var hang: HangSummary?
    public var usage: UsageDay?

    public init(id: UUID = UUID(), app: ReportApp, mac: ReportMac, crash: CrashSummary) {
        self.init(id: id, kind: .crash, app: app, mac: mac)
        self.crash = crash
    }

    public init(id: UUID = UUID(), app: ReportApp, mac: ReportMac, hang: HangSummary) {
        self.init(id: id, kind: .hang, app: app, mac: mac)
        self.hang = hang
    }

    public init(id: UUID = UUID(), app: ReportApp, mac: ReportMac, usage: UsageDay) {
        self.init(id: id, kind: .usage, app: app, mac: mac)
        self.usage = usage
    }

    private init(id: UUID, kind: ReportKind, app: ReportApp, mac: ReportMac) {
        schema = Self.schema
        self.id = id
        self.kind = kind
        self.app = app
        self.mac = mac
    }

    // Sorted keys, as the contract fixtures hold them.
    public func encoded() throws -> Data {
        let data = try JSONEncoder.sorted().encode(self)
        guard data.count <= ReportLimits.maximumBytes else { throw ReportProblem.tooLarge(data.count) }
        return data
    }

    // A file of the outbox: checked, and exactly what the encoder writes, so no key the encoder doesn't write goes.
    public static func decode(_ data: Data) throws -> ReportEnvelope {
        guard data.count <= ReportLimits.maximumBytes else { throw ReportProblem.tooLarge(data.count) }
        let envelope = try JSONDecoder().decode(ReportEnvelope.self, from: data)
        try envelope.check()
        guard try envelope.encoded() == data else { throw ReportProblem.notItsEncoding }
        return envelope
    }

    // The bounds and patterns the site holds (ADR-0126 point 9).
    public func check() throws(ReportProblem) {
        guard schema == Self.schema else { throw .field("schema", "is not \(Self.schema)") }
        try ReportCheck.version(app.version, "app.version")
        try ReportCheck.pattern(mac.model, ReportCheck.model, "mac.model")
        try ReportCheck.pattern(mac.macOS, ReportCheck.macOS, "mac.macOS")
        try ReportCheck.pattern(mac.macOSBuild, ReportCheck.build, "mac.macOSBuild")
        let payloads = [crash != nil, hang != nil, usage != nil].filter(\.self).count
        guard payloads == 1 else { throw .field(kind.rawValue, "is not the one payload") }
        switch kind {
        case .crash:
            guard let crash else { throw .field("crash", "is missing") }
            try crash.check()
        case .hang:
            guard let hang else { throw .field("hang", "is missing") }
            try hang.check()
        case .usage:
            guard let usage else { throw .field("usage", "is missing") }
            try usage.check()
        }
    }
}

public enum ReportProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case field(String, String)
    case tooLarge(Int)
    case notItsEncoding

    public var description: String {
        switch self {
        case .field(let name, let problem): "\(name) \(problem)"
        case .tooLarge(let size): "it takes \(size) bytes, past \(ReportLimits.maximumBytes)"
        case .notItsEncoding: "it is not what the app writes"
        }
    }
}

public enum ReportLimits {
    public static let maximumBytes = 64 << 10
    // An .ips read whole for a summary.
    public static let reportBytes = 4 << 20
    public static let frames = 64
    public static let images = 2 * frames
    public static let stackNodes = 512
    public static let threads = 32
    public static let depth = 128
    public static let text = 160
    public static let outbox: [ReportKind: Int] = [.crash: 20, .hang: 20, .usage: 7]
    public static let sent = 50
    public static let sentAge: TimeInterval = 30 * 86400
    public static let postsPerRound = 20
    public static let betweenPosts = Duration.seconds(1)
    public static let firstRound = Duration.seconds(60)
    public static let roundEvery = Duration.seconds(86400)
    // Retry-After's cap.
    public static let longestWait: TimeInterval = 86400
    // A hang's length in milliseconds, which the site also bounds.
    public static let longestHang = 86_400_000
    public static let usageDays = 7
    public static let trailRecords = 100_000
    public static let incidentAge: TimeInterval = 30 * 86400
    public static let discoveryBytes = 4096
    // A count in a usage day, and a sample count of a hang's frame.
    public static let count = 1_000_000
    // A code or an image offset past it reads as an address.
    public static let code = Int(UInt32.max)
    public static let offset = 1 << 40
}

// A text a summary keeps: a name, a symbol or a subtype Apple or OSMates wrote. Anything with a character outside the
// set, past 160 characters or with a hex literal of more than 4 digits, which is how an address looks, is dropped.
public enum ReportText {
    // Objective-C's and Swift's symbols use brackets, angle brackets, `#`, `$`, `&` and `*`.
    public static let allowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 :,._()=+-[]<>#$&*")

    public static func safe(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.count <= ReportLimits.text,
            text.unicodeScalars.allSatisfy(allowed.contains), text.firstMatch(of: /0[xX][0-9a-fA-F]{5,}/) == nil
        else { return nil }
        return text
    }
}

// How long the crashed process had run.
public enum RunTime: String, Codable, Hashable, Sendable, CaseIterable {
    case under10s, under1m, under10m, under1h, under1d, longer

    public init?(seconds: TimeInterval) {
        switch seconds {
        case ..<0: return nil
        case ..<10: self = .under10s
        case ..<60: self = .under1m
        case ..<600: self = .under10m
        case ..<3600: self = .under1h
        case ..<86400: self = .under1d
        default: self = .longer
        }
    }
}

// An image a crash's frames or a hang's stack name: its UUID, and its name only when Apple or OSMates gave it.
public struct ReportImage: Codable, Hashable, Sendable {
    // OSMates' own images, whatever their path: a fixed name leaks nothing. OSMatesCore is the framework every program
    // runs most of its code in (ADR-0220).
    public static let ownNames: Set<String> = [
        "OSMates", "osmatesd", "osmates", "OSMatesWorker", "OSMatesCore", "Sparkle",
    ]
    // Where only Apple's code is: the sealed system volume's folders and the cryptexes. Not `/System/Volumes/`, where
    // the data volume is mounted.
    public static let applePaths = [
        "/System/Library/", "/System/iOSSupport/", "/System/Cryptexes/", "/System/Volumes/Preboot/Cryptexes/",
        "/usr/lib/",
    ]

    public var uuid: String?
    public var name: String?

    public init(uuid: String?, name: String?) {
        self.uuid = uuid
        self.name = name
    }

    // The name is kept for OSMates' names and for images under Apple's folders; any other keeps its UUID only.
    public init(uuid: String?, name: String?, path: String?) {
        let canonical = uuid.flatMap { UUID(uuidString: $0) }.map { $0.uuidString.lowercased() }
        let isApple = path.map { path in Self.applePaths.contains { path.hasPrefix($0) } } ?? false
        let named = name.map { Self.ownNames.contains($0) || isApple } ?? false
        self.init(uuid: canonical, name: named ? ReportText.safe(name) : nil)
    }

    public var keepsSymbols: Bool { name != nil }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(name, forKey: .name)
    }

    func check(_ field: String) throws(ReportProblem) {
        if let uuid { try ReportCheck.pattern(uuid, ReportCheck.uuid, field + ".uuid") }
        try ReportCheck.text(name, field + ".name")
    }
}

// A UTC day as `2026-10-31`.
public enum ReportDay {
    public static func text(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
    }

    public static func interval(_ day: String) -> DateInterval? {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
            let start = try? Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().parse(day),
            text(start) == day
        else { return nil }
        return DateInterval(start: start, duration: 86400)
    }
}

enum ReportCheck {
    static var uuid: Regex<Substring> { /[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/ }
    static var model: Regex<Substring> { /[A-Za-z]{1,24}[0-9]{1,3},[0-9]{1,3}/ }
    static var macOS: Regex<Substring> { /[0-9]{2}(?:\.[0-9]{1,2}){0,2}/ }
    // A security response build has six digits and a letter: 22F770820d.
    static var build: Regex<Substring> { /[0-9]{2}[A-Z][0-9]{1,6}[a-z]?/ }
    static var exceptionType: Regex<Substring> { /EXC_[A-Z0-9_]{1,40}/ }
    static var signal: Regex<Substring> { /SIG[A-Z0-9]{1,12}/ }
    static var namespace: Regex<Substring> { /[A-Z0-9_]{1,40}/ }

    static func pattern(_ value: String, _ pattern: Regex<Substring>, _ field: String) throws(ReportProblem) {
        guard value.wholeMatch(of: pattern) != nil else { throw .field(field, "is not of its pattern") }
    }

    static func optional(_ value: String?, _ pattern: Regex<Substring>, _ field: String) throws(ReportProblem) {
        if let value { try Self.pattern(value, pattern, field) }
    }

    // 1.2.3, with a pre-release or build after `-` or `+`.
    static func version(_ value: String, _ field: String) throws(ReportProblem) {
        guard value.count <= 32, value.wholeMatch(of: /[0-9]+(\.[0-9]+){0,3}([-+][0-9A-Za-z.-]+)?/) != nil else {
            throw .field(field, "is not a version")
        }
    }

    static func day(_ value: String, _ field: String) throws(ReportProblem) {
        guard ReportDay.interval(value) != nil else { throw .field(field, "is not a day") }
    }

    static func text(_ value: String?, _ field: String) throws(ReportProblem) {
        guard let value else { return }
        guard ReportText.safe(value) == value else { throw .field(field, "is not a kept text") }
    }

    static func range(_ value: Int?, _ range: ClosedRange<Int>, _ field: String) throws(ReportProblem) {
        guard let value else { return }
        guard range.contains(value) else { throw .field(field, "is out of range") }
    }
}
