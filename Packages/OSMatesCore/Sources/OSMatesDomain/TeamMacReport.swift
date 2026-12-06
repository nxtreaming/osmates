import Foundation

// What a Mac its team approved sends the team once a day: the app, the Mac, the managed keys in force and each library
// machine as enums, versions, counts and opaque identifiers, never a name, a path or anything a guest wrote
// (ADR-0239). Its names are those of the account's `/v2` API, which takes it as it is encoded here.
public struct TeamMacReport: Codable, Hashable, Sendable {
    public static let schema = 1
    public static let maximumBytes = 64 << 10
    public static let maximumMachines = 256

    public struct App: Codable, Hashable, Sendable {
        public var version: String
        public var channel: ReportChannel
        public var edition: Edition
        public var basis: EditionBasis

        public init(version: String, channel: ReportChannel, edition: Edition, basis: EditionBasis) {
            self.version = version
            self.channel = channel
            self.edition = edition
            self.basis = basis
        }
    }

    public struct Mac: Codable, Hashable, Sendable {
        public var macOS: String
        public var model: String
        public var memoryGiB: Int
        // In steps of 10 GB, rounded down; nil when the library's volume couldn't be read.
        public var libraryFreeGB: Int?
        // Whether the account's key can live in a Secure Enclave rather than in software.
        public var secureEnclave: Bool

        public init(macOS: String, model: String, memoryGiB: Int, libraryFreeGB: Int?, secureEnclave: Bool) {
            self.macOS = macOS
            self.model = model
            self.memoryGiB = memoryGiB
            self.libraryFreeGB = libraryFreeGB
            self.secureEnclave = secureEnclave
        }

        enum CodingKeys: String, CodingKey {
            case macOS = "macos"
            case model
            case memoryGiB = "memory_gib"
            case libraryFreeGB = "library_free_gb"
            case secureEnclave = "secure_enclave"
        }
    }

    public struct Policy: Codable, Hashable, Sendable {
        // A key in force and the SHA-256 of its value as the policy read it, so the team can tell its own profile.
        public struct Key: Codable, Hashable, Sendable {
            public var key: ManagedKey
            public var sha256: String

            public init(key: ManagedKey, sha256: String) {
                self.key = key
                self.sha256 = sha256
            }
        }

        public var keys: [Key]
        public var problems: Int

        public init(keys: [Key], problems: Int) {
            self.keys = keys
            self.problems = problems
        }
    }

    public struct AuditExport: Codable, Hashable, Sendable {
        public var day: String
        public var outcome: AuditExportRun.Outcome

        public init(day: String, outcome: AuditExportRun.Outcome) {
            self.day = day
            self.outcome = outcome
        }
    }

    public struct Source: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
            case catalog
            case restoreImage = "restore-image"
            case disc
            case diskImage = "disk-image"
            case otherApp = "other-app"
            case registry
            case other
        }

        public var kind: Kind
        // The template of OSMates' own catalog it was made from, by its ID.
        public var image: String?
        // `registry/repository@sha256:<hex>` and the ID of the key that verified it, only from a repository the
        // organization's ImageRepositories names; another registry's pull is its kind alone.
        public var reference: String?
        public var signer: String?

        public init(kind: Kind, image: String? = nil, reference: String? = nil, signer: String? = nil) {
            self.kind = kind
            self.image = image
            self.reference = reference
            self.signer = signer
        }
    }

    public struct Machine: Codable, Hashable, Sendable {
        // HMAC-SHA256 of the machine's identifier under this install's key for the team.
        public var id: String
        public var system: GuestOperatingSystem
        public var version: String?
        public var source: Source
        // What runs, within the organization's keys.
        public var egress: EgressMode
        public var shares: Bool
        public var clipboard: ClipboardSharing
        public var preset: MachinePreset?
        public var cpus: Int
        public var memory: UInt64
        public var disk: UInt64

        public init(
            id: String, system: GuestOperatingSystem, version: String? = nil, source: Source, egress: EgressMode,
            shares: Bool, clipboard: ClipboardSharing, preset: MachinePreset? = nil, cpus: Int, memory: UInt64,
            disk: UInt64
        ) {
            self.id = id
            self.system = system
            self.version = version
            self.source = source
            self.egress = egress
            self.shares = shares
            self.clipboard = clipboard
            self.preset = preset
            self.cpus = cpus
            self.memory = memory
            self.disk = disk
        }
    }

    public var schema: Int
    // A random UUID in lower case, which makes a resend idempotent.
    public var id: String
    public var team: AccountTeamID
    // The UTC day it was made.
    public var day: String
    public var app: App
    public var mac: Mac
    public var policy: Policy
    public var auditExport: AuditExport?
    public var ephemeralMachines: Int
    public var machines: [Machine]
    // How many machines past the most a report holds were left out; nil when none were.
    public var omittedMachines: Int?

    public init(
        id: String = UUID().uuidString.lowercased(), team: AccountTeamID, day: String, app: App, mac: Mac,
        policy: Policy, auditExport: AuditExport? = nil, ephemeralMachines: Int = 0, machines: [Machine] = [],
        omittedMachines: Int? = nil
    ) {
        schema = Self.schema
        self.id = id
        self.team = team
        self.day = day
        self.app = app
        self.mac = mac
        self.policy = policy
        self.auditExport = auditExport
        self.ephemeralMachines = ephemeralMachines
        self.machines = machines
        self.omittedMachines = omittedMachines
    }

    enum CodingKeys: String, CodingKey {
        case schema, id, team, day, app, mac, policy
        case auditExport = "audit_export"
        case ephemeralMachines = "ephemeral_machines"
        case machines
        case omittedMachines = "omitted_machines"
    }

    // Sorted keys, as the service and Show Report take it.
    public func encoded() throws -> Data {
        try check()
        let data = try JSONEncoder.sorted().encode(self)
        guard data.count <= Self.maximumBytes else { throw TeamMacReportProblem.tooLarge(data.count) }
        return data
    }

    // The pending file: checked, and exactly what the encoder writes, so no key the encoder doesn't write goes.
    public static func decode(_ data: Data) throws -> TeamMacReport {
        guard data.count <= maximumBytes else { throw TeamMacReportProblem.tooLarge(data.count) }
        let report = try JSONDecoder().decode(TeamMacReport.self, from: data)
        guard try report.encoded() == data else { throw TeamMacReportProblem.notItsEncoding }
        return report
    }

    // The bounds and patterns the published schema holds.
    public func check() throws(TeamMacReportProblem) {
        guard schema == Self.schema else { throw .field("schema", "is not \(Self.schema)") }
        try Self.match(id, Pattern.id, "id")
        try Self.match(day, Pattern.day, "day")
        guard ReportDay.interval(day) != nil else { throw .field("day", "is not a day") }
        try Self.match(app.version, Pattern.appVersion, "app.version")
        try Self.match(mac.macOS, Pattern.macOS, "mac.macos")
        try Self.match(mac.model, Pattern.model, "mac.model")
        try Self.within(mac.memoryGiB, Limits.memoryGiB, "mac.memory_gib")
        if let free = mac.libraryFreeGB {
            try Self.within(free, Limits.libraryFreeGB, "mac.library_free_gb")
            guard free % 10 == 0 else { throw .field("mac.library_free_gb", "is not in steps of 10") }
        }
        guard policy.keys.count <= ManagedKey.allCases.count,
            Set(policy.keys.map(\.key)).count == policy.keys.count
        else { throw .field("policy.keys", "names a key twice") }
        for (index, key) in policy.keys.enumerated() {
            try Self.match(key.sha256, Pattern.sha256, "policy.keys[\(index)].sha256")
        }
        try Self.within(policy.problems, Limits.problems, "policy.problems")
        if let auditExport {
            try Self.match(auditExport.day, Pattern.day, "audit_export.day")
            guard ReportDay.interval(auditExport.day) != nil else { throw .field("audit_export.day", "is not a day") }
        }
        try Self.within(ephemeralMachines, Limits.count, "ephemeral_machines")
        guard machines.count <= Self.maximumMachines else {
            throw .field("machines", "holds more than \(Self.maximumMachines)")
        }
        if let omittedMachines {
            try Self.within(omittedMachines, 1...Limits.count.upperBound, "omitted_machines")
        }
        guard Set(machines.map(\.id)).count == machines.count else { throw .field("machines", "names a machine twice") }
        for (index, machine) in machines.enumerated() {
            try machine.check("machines[\(index)]")
        }
    }

    public enum Limits {
        public static let memoryGiB = 0...16_384
        public static let libraryFreeGB = 0...1_000_000
        public static let problems = 0...1_000
        public static let count = 0...100_000
        public static let cpus = 1...1_024
        public static let machineMemory: ClosedRange<UInt64> = 0...(1 << 44)
        public static let disk: ClosedRange<UInt64> = 0...(1 << 50)
        public static let appVersion = 32
        public static let reference = 400
    }

    // ECMA-262 patterns, which JSON Schema doesn't anchor, so each holds its own anchors.
    public enum Pattern {
        public static let id = "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"
        public static let team = "^team_[0-7][0-9a-hjkmnp-tv-z]{25}$"
        public static let day = "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"
        public static let appVersion = "^[0-9]+(\\.[0-9]+){0,3}([-+][0-9A-Za-z.-]+)?$"
        public static let macOS = "^[0-9]{2}(\\.[0-9]{1,2}){0,2}$"
        public static let model = "^[A-Za-z]{1,24}[0-9]{1,3},[0-9]{1,3}$"
        public static let sha256 = "^[0-9a-f]{64}$"
        public static let version = "^[0-9]{1,4}(\\.[0-9]{1,4}){0,3}( \\([0-9A-Za-z]{1,12}\\))?$"
        public static let image = "^[a-z0-9][a-z0-9.-]{0,63}$"
        public static let reference =
            "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?(/[a-z0-9]+([._-]+[a-z0-9]+)*)+@sha256:[0-9a-f]{64}$"
    }

    static func match(_ value: String, _ pattern: String, _ field: String) throws(TeamMacReportProblem) {
        guard let regex = try? Regex(pattern), value.wholeMatch(of: regex) != nil else {
            throw .field(field, "is not of its pattern")
        }
    }

    static func within<Value: Comparable>(_ value: Value, _ range: ClosedRange<Value>, _ field: String)
        throws(TeamMacReportProblem)
    {
        guard range.contains(value) else { throw .field(field, "is out of its bounds") }
    }
}

extension TeamMacReport.Machine {
    func check(_ field: String) throws(TeamMacReportProblem) {
        try TeamMacReport.match(id, TeamMacReport.Pattern.sha256, field + ".id")
        if let version {
            try TeamMacReport.match(version, TeamMacReport.Pattern.version, field + ".version")
        }
        try source.check(field + ".source")
        try TeamMacReport.within(cpus, TeamMacReport.Limits.cpus, field + ".cpus")
        try TeamMacReport.within(memory, TeamMacReport.Limits.machineMemory, field + ".memory")
        try TeamMacReport.within(disk, TeamMacReport.Limits.disk, field + ".disk")
    }
}

extension TeamMacReport.Source {
    func check(_ field: String) throws(TeamMacReportProblem) {
        if let image {
            try TeamMacReport.match(image, TeamMacReport.Pattern.image, field + ".image")
            guard MachineTemplate.named(image) != nil else {
                throw .field(field + ".image", "is no template of OSMates' catalog")
            }
        }
        guard reference == nil || kind == .registry, signer == nil || reference != nil else {
            throw .field(field + ".reference", "goes with a registry's source alone")
        }
        if let reference {
            guard reference.count <= TeamMacReport.Limits.reference else {
                throw .field(field + ".reference", "is longer than \(TeamMacReport.Limits.reference)")
            }
            try TeamMacReport.match(reference, TeamMacReport.Pattern.reference, field + ".reference")
        }
        if let signer {
            try TeamMacReport.match(signer, TeamMacReport.Pattern.sha256, field + ".signer")
        }
    }
}

public enum TeamMacReportProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case field(String, String)
    case tooLarge(Int)
    case notItsEncoding

    public var description: String {
        switch self {
        case .field(let name, let problem): "\(name) \(problem)"
        case .tooLarge(let size): "it takes \(size) bytes, past \(TeamMacReport.maximumBytes)"
        case .notItsEncoding: "it is not what OSMates writes"
        }
    }
}
