import Foundation

// What a Mac its team approved sends the team once a day: the app, the Mac, the managed keys in force and each library
// machine as enums, versions, counts and opaque identifiers, never a name, a path or anything a guest wrote
// (ADR-0239). It is the body of the account service's `PUT /v2/devices/{id}/report` as it is encoded here, so its
// members, enums and bounds are the service's.
public struct TeamMacReport: Codable, Hashable, Sendable {
    public static let maximumBytes = 256 << 10
    public static let maximumMachines = 256
    public static let maximumKeys = 64
    // The version of the notice Settings > Account shows, which the request to the team carries and the service's
    // metadata must name (ADR-0239 point 12). A change to the notice's words changes it.
    public static let noticeVersion = "2026-12-06"

    public enum Channel: String, Codable, Hashable, Sendable, CaseIterable {
        case stable, beta

        public init(infoPlistValue: String?) {
            self = infoPlistValue == "beta" ? .beta : .stable
        }
    }

    public struct App: Codable, Hashable, Sendable {
        public var version: String
        public var channel: Channel

        public init(version: String, channel: Channel) {
            self.version = version
            self.channel = channel
        }
    }

    // A key in force and the SHA-256 of its value as the policy read it, so the team can tell its own profile.
    public struct Key: Codable, Hashable, Sendable {
        public var name: ManagedKey
        public var valueSHA256: String

        public init(name: ManagedKey, valueSHA256: String) {
            self.name = name
            self.valueSHA256 = valueSHA256
        }

        enum CodingKeys: String, CodingKey {
            case name
            case valueSHA256 = "value_sha256"
        }
    }

    public struct AuditExport: Codable, Hashable, Sendable {
        // The UTC day of the last run.
        public var lastDay: String
        public var ok: Bool

        public init(lastDay: String, ok: Bool) {
            self.lastDay = lastDay
            self.ok = ok
        }

        enum CodingKeys: String, CodingKey {
            case lastDay = "last_day"
            case ok
        }
    }

    public enum System: String, Codable, Hashable, Sendable, CaseIterable {
        case macos, linux, windows, freebsd

        public init(_ system: GuestOperatingSystem) {
            switch system {
            case .macOS: self = .macos
            case .linux: self = .linux
            case .windows: self = .windows
            case .freeBSD: self = .freebsd
            }
        }
    }

    public enum Source: String, Codable, Hashable, Sendable, CaseIterable {
        // A template of OSMates' catalog, named by `catalog_image`.
        case catalog
        case restoreImage = "restore_image"
        case disc
        // A disk image the person handed over, or a machine another app made.
        case `import`
        case registry
        case other
    }

    // An image pulled from a repository the organization's ImageRepositories names, by its digest, and the ID of the
    // organization's key whose signature the pull verified.
    public struct Image: Codable, Hashable, Sendable {
        public var repository: String
        public var digest: String
        public var signerKeyID: String?

        public init(repository: String, digest: String, signerKeyID: String? = nil) {
            self.repository = repository
            self.digest = digest
            self.signerKeyID = signerKeyID
        }

        enum CodingKeys: String, CodingKey {
            case repository, digest
            case signerKeyID = "signer_key_id"
        }
    }

    public enum Clipboard: String, Codable, Hashable, Sendable, CaseIterable {
        case off
        case toGuest = "to_guest"
        case toMac = "to_mac"
        case both

        public init(_ sharing: ClipboardSharing) {
            switch sharing {
            case .off: self = .off
            case .toGuest: self = .toGuest
            case .toMac: self = .toMac
            case .both: self = .both
            }
        }
    }

    public enum Sandbox: String, Codable, Hashable, Sendable, CaseIterable {
        case none
        case agentSandbox = "agent_sandbox"

        public init(_ preset: MachinePreset?) {
            switch preset {
            case .agentSandbox: self = .agentSandbox
            case nil: self = .none
            }
        }
    }

    public struct Machine: Codable, Hashable, Sendable {
        // HMAC-SHA256 of the machine's identifier under this install's key for the team.
        public var id: String
        public var system: System
        public var version: String?
        public var source: Source
        public var catalogImage: String?
        public var image: Image?
        // What runs, within the organization's keys.
        public var egress: EgressMode
        public var shares: Bool
        public var clipboard: Clipboard
        public var sandbox: Sandbox
        public var cpus: Int
        public var memoryMiB: Int
        public var diskGiB: Int

        public init(
            id: String, system: System, version: String? = nil, source: Source, catalogImage: String? = nil,
            image: Image? = nil, egress: EgressMode, shares: Bool, clipboard: Clipboard, sandbox: Sandbox = .none,
            cpus: Int, memoryMiB: Int, diskGiB: Int
        ) {
            self.id = id
            self.system = system
            self.version = version
            self.source = source
            self.catalogImage = catalogImage
            self.image = image
            self.egress = egress
            self.shares = shares
            self.clipboard = clipboard
            self.sandbox = sandbox
            self.cpus = cpus
            self.memoryMiB = memoryMiB
            self.diskGiB = diskGiB
        }

        enum CodingKeys: String, CodingKey {
            case id, system, version, source
            case catalogImage = "catalog_image"
            case image, egress, shares, clipboard, sandbox, cpus
            case memoryMiB = "memory_mib"
            case diskGiB = "disk_gib"
        }
    }

    // A UUIDv7 of the hour it was made, which makes a resend idempotent.
    public var id: String
    public var app: App
    public var edition: Edition
    public var macOS: String
    public var model: String
    public var memoryGiB: Int
    // In steps of 10 GB, rounded down.
    public var libraryFreeGB: Int
    // Whether the account's key can live in a Secure Enclave rather than in software.
    public var secureEnclave: Bool
    public var managedKeys: [Key]
    public var managedProblems: Int
    public var auditExport: AuditExport?
    public var ephemeralMachines: Int
    public var machines: [Machine]

    public init(
        id: String = TeamMacReport.newID(), app: App, edition: Edition, macOS: String, model: String, memoryGiB: Int,
        libraryFreeGB: Int, secureEnclave: Bool, managedKeys: [Key] = [], managedProblems: Int = 0,
        auditExport: AuditExport? = nil, ephemeralMachines: Int = 0, machines: [Machine] = []
    ) {
        self.id = id
        self.app = app
        self.edition = edition
        self.macOS = macOS
        self.model = model
        self.memoryGiB = memoryGiB
        self.libraryFreeGB = libraryFreeGB
        self.secureEnclave = secureEnclave
        self.managedKeys = managedKeys
        self.managedProblems = managedProblems
        self.auditExport = auditExport
        self.ephemeralMachines = ephemeralMachines
        self.machines = machines
    }

    enum CodingKeys: String, CodingKey {
        case id, app, edition
        case macOS = "macos"
        case model
        case memoryGiB = "memory_gib"
        case libraryFreeGB = "library_free_gb"
        case secureEnclave = "secure_enclave"
        case managedKeys = "managed_keys"
        case managedProblems = "managed_problems"
        case auditExport = "audit_export"
        case ephemeralMachines = "ephemeral_machines"
        case machines
    }

    // RFC 9562's version 7: the milliseconds since 1970 in its first 48 bits, then random bits. The time is the start
    // of the UTC hour, since the service keeps a report's time to the hour and the id must say no more.
    public static func newID(at now: Date = .now) -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let hour = (max(0, now.timeIntervalSince1970) / 3600).rounded(.down) * 3600
        let milliseconds = UInt64(hour * 1000)
        for index in 0..<6 {
            bytes[index] = UInt8(truncatingIfNeeded: milliseconds >> (8 * (5 - index)))
        }
        bytes[6] = 0x70 | (bytes[6] & 0x0F)
        bytes[8] = 0x80 | (bytes[8] & 0x3F)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(hex.dropFirst(range.lowerBound).prefix(range.count))
        }.joined(separator: "-")
    }

    // Sorted keys, as the service and Show Report take it.
    public func encoded() throws -> Data {
        try check()
        let data = try JSONEncoder.sorted().encode(self)
        guard data.count <= Self.maximumBytes else { throw TeamMacReportProblem.tooLarge(data.count) }
        return data
    }

    // The kept report: checked, and exactly what the encoder writes, so no key the encoder doesn't write goes.
    public static func decode(_ data: Data) throws -> TeamMacReport {
        guard data.count <= maximumBytes else { throw TeamMacReportProblem.tooLarge(data.count) }
        let report = try JSONDecoder().decode(TeamMacReport.self, from: data)
        guard try report.encoded() == data else { throw TeamMacReportProblem.notItsEncoding }
        return report
    }

    // The bounds and patterns the published schema and the account service hold.
    public func check() throws(TeamMacReportProblem) {
        try Self.match(id, Pattern.id, "id")
        try Self.match(app.version, Pattern.appVersion, "app.version")
        try Self.match(macOS, Pattern.version, "macos")
        try Self.match(model, Pattern.model, "model")
        try Self.within(memoryGiB, Limits.memoryGiB, "memory_gib")
        try Self.within(libraryFreeGB, Limits.libraryFreeGB, "library_free_gb")
        guard libraryFreeGB % 10 == 0 else { throw .field("library_free_gb", "is not in steps of 10") }
        guard managedKeys.count <= Self.maximumKeys, Set(managedKeys.map(\.name)).count == managedKeys.count else {
            throw .field("managed_keys", "names a key twice")
        }
        for (index, key) in managedKeys.enumerated() {
            try Self.match(key.valueSHA256, Pattern.sha256, "managed_keys[\(index)].value_sha256")
        }
        try Self.within(managedProblems, Limits.problems, "managed_problems")
        if let auditExport {
            try Self.match(auditExport.lastDay, Pattern.day, "audit_export.last_day")
            guard ReportDay.interval(auditExport.lastDay) != nil else {
                throw .field("audit_export.last_day", "is not a day")
            }
        }
        try Self.within(ephemeralMachines, Limits.ephemeralMachines, "ephemeral_machines")
        guard machines.count <= Self.maximumMachines else {
            throw .field("machines", "holds more than \(Self.maximumMachines)")
        }
        guard Set(machines.map(\.id)).count == machines.count else { throw .field("machines", "names a machine twice") }
        for (index, machine) in machines.enumerated() {
            try machine.check("machines[\(index)]")
        }
    }

    public enum Limits {
        public static let memoryGiB = 1...4_096
        public static let libraryFreeGB = 0...10_000_000
        public static let problems = 0...1_000
        public static let ephemeralMachines = 0...10_000
        public static let cpus = 1...1_024
        public static let memoryMiB = 1...4_194_304
        public static let diskGiB = 1...1_048_576
        public static let repository = 255
    }

    // ECMA-262 patterns, which JSON Schema doesn't anchor, so each holds its own anchors. They are the account
    // service's, so a report that passes here passes there.
    public enum Pattern {
        public static let id = "^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
        public static let team = "^team_[0-7][0-9a-hjkmnp-tv-z]{25}$"
        public static let day = "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"
        public static let appVersion = "^[0-9]{1,4}(\\.[0-9]{1,4}){1,3}(-[0-9A-Za-z.]{1,24})?$"
        public static let model = "^[A-Za-z]{1,20}[0-9]{1,3},[0-9]{1,3}$"
        public static let sha256 = "^[0-9a-f]{64}$"
        // The Mac's macOS and a machine's system: digits, with a build in brackets.
        public static let version = "^[0-9]{1,4}(\\.[0-9]{1,4}){0,3}( \\([0-9A-Za-z]{1,12}\\))?$"
        public static let catalogImage = "^[a-z0-9][a-z0-9.-]{0,63}$"
        public static let repository =
            "^[a-z0-9]([a-z0-9.-]{0,252}[a-z0-9])?(:[0-9]{1,5})?(/[a-z0-9]+([._-][a-z0-9]+)*){1,16}$"
        public static let digest = "^sha256:[0-9a-f]{64}$"
        public static let signerKeyID = "^[A-Za-z0-9._:-]{1,128}$"
    }

    static func match(_ value: String, _ pattern: String, _ field: String) throws(TeamMacReportProblem) {
        guard let regex = try? Regex(pattern), value.wholeMatch(of: regex) != nil else {
            throw .field(field, "is not of its pattern")
        }
    }

    static func matches(_ value: String, _ pattern: String) -> Bool {
        (try? match(value, pattern, "")) != nil
    }

    static func within(_ value: Int, _ range: ClosedRange<Int>, _ field: String) throws(TeamMacReportProblem) {
        guard range.contains(value) else { throw .field(field, "is out of its bounds") }
    }
}

extension TeamMacReport.Machine {
    func check(_ field: String) throws(TeamMacReportProblem) {
        try TeamMacReport.match(id, TeamMacReport.Pattern.sha256, field + ".id")
        if let version {
            try TeamMacReport.match(version, TeamMacReport.Pattern.version, field + ".version")
        }
        if let catalogImage {
            guard source == .catalog else { throw .field(field + ".catalog_image", "goes with a catalog source alone") }
            try TeamMacReport.match(catalogImage, TeamMacReport.Pattern.catalogImage, field + ".catalog_image")
            guard MachineTemplate.named(catalogImage) != nil else {
                throw .field(field + ".catalog_image", "is no template of OSMates' catalog")
            }
        }
        if let image {
            guard source == .registry else { throw .field(field + ".image", "goes with a registry source alone") }
            guard image.repository.count <= TeamMacReport.Limits.repository else {
                throw .field(field + ".image.repository", "is longer than \(TeamMacReport.Limits.repository)")
            }
            try TeamMacReport.match(image.repository, TeamMacReport.Pattern.repository, field + ".image.repository")
            try TeamMacReport.match(image.digest, TeamMacReport.Pattern.digest, field + ".image.digest")
            if let signer = image.signerKeyID {
                try TeamMacReport.match(signer, TeamMacReport.Pattern.signerKeyID, field + ".image.signer_key_id")
            }
        }
        try TeamMacReport.within(cpus, TeamMacReport.Limits.cpus, field + ".cpus")
        try TeamMacReport.within(memoryMiB, TeamMacReport.Limits.memoryMiB, field + ".memory_mib")
        try TeamMacReport.within(diskGiB, TeamMacReport.Limits.diskGiB, field + ".disk_gib")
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
