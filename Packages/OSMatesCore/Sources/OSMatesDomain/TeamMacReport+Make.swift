import CryptoKit
import Foundation

extension TeamMacReport {
    // What a report is made of: osmatesd's own records, and nothing a guest reported (ADR-0239 point 7).
    public struct Records: Sendable {
        public var now: Date
        public var build: EditionBuild
        public var entitlement: Entitlement
        public var host: HostDescription
        // The library volume's free bytes; nil when it couldn't be read.
        public var libraryFree: UInt64?
        public var secureEnclave: Bool
        public var policy: ManagedPolicy
        // Nil when osmatesd couldn't tell.
        public var auditExport: AuditExportScheduleStatus?
        public var machines: [MachineConfiguration]

        public init(
            now: Date, build: EditionBuild, entitlement: Entitlement, host: HostDescription, libraryFree: UInt64?,
            secureEnclave: Bool, policy: ManagedPolicy, auditExport: AuditExportScheduleStatus?,
            machines: [MachineConfiguration]
        ) {
            self.now = now
            self.build = build
            self.entitlement = entitlement
            self.host = host
            self.libraryFree = libraryFree
            self.secureEnclave = secureEnclave
            self.policy = policy
            self.auditExport = auditExport
            self.machines = machines
        }
    }

    // `key` is this install's HMAC key for the team, which keeps each machine's `id` from one report to the next and
    // ties it to no other team. Machines past the most a report holds are left out, by their `id`'s order.
    public static func make(from records: Records, key: SymmetricKey, id: String? = nil) -> TeamMacReport {
        let kept = records.machines.filter { !$0.isEphemeral }
        let machines = kept.map { machine(of: $0, key: key, policy: records.policy) }.sorted { $0.id < $1.id }
        // The service takes no report without the member, so an unreadable volume reads as 0.
        let freeGB = records.libraryFree.map { Int(min($0 / 10_000_000_000, 1_000_000)) * 10 } ?? 0
        return TeamMacReport(
            id: id ?? newID(at: records.now),
            app: App(version: records.build.version, channel: Channel(infoPlistValue: records.build.channel)),
            edition: records.entitlement.edition, macOS: macOS(of: records.host), model: records.host.model,
            memoryGiB: clamped(records.host.memory >> 30, Limits.memoryGiB), libraryFreeGB: freeGB,
            secureEnclave: records.secureEnclave,
            managedKeys: records.policy.entries.prefix(maximumKeys).map {
                Key(name: $0.key, valueSHA256: digest(of: $0))
            },
            managedProblems: min(records.policy.problems.count, Limits.problems.upperBound),
            auditExport: auditExport(of: records.auditExport),
            ephemeralMachines: min(records.machines.count - kept.count, Limits.ephemeralMachines.upperBound),
            machines: Array(machines.prefix(maximumMachines)))
    }

    // Up to three numbers of the Mac's macOS, with its build when it reads as one.
    static func macOS(of host: HostDescription) -> String {
        let numbers = MacOSVersion(host.macOS).map { $0.components.prefix(3).map(String.init).joined(separator: ".") }
        guard let numbers else { return host.macOS }
        let withBuild = "\(numbers) (\(host.macOSBuild))"
        return matches(withBuild, Pattern.version) ? withBuild : numbers
    }

    // The last run's day and outcome, only while a folder is set.
    static func auditExport(of status: AuditExportScheduleStatus?) -> AuditExport? {
        guard let status, status.folder != nil, let last = status.last else { return nil }
        return AuditExport(lastDay: ReportDay.text(last.time), ok: last.outcome == .exported)
    }

    static func machine(of machine: MachineConfiguration, key: SymmetricKey, policy: ManagedPolicy) -> Machine {
        let origin = origin(of: machine, policy: policy)
        return Machine(
            id: identifier(of: machine.id, key: key), system: System(machine.operatingSystem),
            version: version(of: machine), source: origin.source, catalogImage: origin.catalogImage,
            image: origin.image, egress: policy.narrowed(machine.egress ?? .open).mode,
            shares: !machine.shares.isEmpty && policy.allows(.allowShares),
            clipboard: Clipboard(policy.allows(.allowClipboard) ? machine.clipboard : .off),
            sandbox: Sandbox(machine.preset), cpus: clamped(machine.cpuCount, Limits.cpus),
            memoryMiB: clamped(machine.memorySize >> 20, Limits.memoryMiB),
            diskGiB: clamped(machine.diskSize >> 30, Limits.diskGiB))
    }

    public static func identifier(of machine: VirtualMachineID, key: SymmetricKey) -> String {
        let bytes = withUnsafeBytes(of: machine.rawValue.uuid) { Data($0) }
        return HMAC<SHA256>.authenticationCode(for: bytes, using: key).map { String(format: "%02x", $0) }.joined()
    }

    // A macOS machine's version as its agent last gave it, digits only, else its restore image's with the build; any
    // other system's as its image recorded it. A text outside the pattern is left out.
    static func version(of machine: MachineConfiguration) -> String? {
        var candidates: [String] = []
        if machine.operatingSystem == .macOS, let reported = machine.macOS?.version {
            candidates.append(reported.description)
        }
        if let version = machine.source?.version {
            if let build = machine.source?.build {
                candidates.append("\(version) (\(build))")
            }
            candidates.append(version)
        }
        return candidates.first { matches($0, Pattern.version) }
    }

    struct Origin: Hashable, Sendable {
        var source: Source
        var catalogImage: String?
        var image: Image?
    }

    // What the machine was made from. A registry's repository, digest and signer go only for a repository the
    // organization names; a catalog's ID only for a template OSMates ships.
    static func origin(of machine: MachineConfiguration, policy: ManagedPolicy) -> Origin {
        if let pulled = machine.pulledFrom {
            guard let reference = try? RegistryReference(parsing: pulled.reference),
                policy.imageRepositories?.contains(where: {
                    $0.registry == reference.registry && $0.repository == reference.repository
                }) == true
            else { return Origin(source: .registry) }
            let repository = "\(reference.registry)/\(reference.repository)"
            guard repository.count <= Limits.repository, matches(repository, Pattern.repository),
                matches(pulled.digest, Pattern.digest)
            else { return Origin(source: .registry) }
            let signer = pulled.signedBy.flatMap { matches($0, Pattern.signerKeyID) ? $0 : nil }
            return Origin(
                source: .registry, image: Image(repository: repository, digest: pulled.digest, signerKeyID: signer))
        }
        if machine.imported != nil {
            return Origin(source: .import)
        }
        guard let template = machine.source.flatMap({ MachineTemplate.named($0.image) }) else {
            return Origin(source: .other)
        }
        switch template.source {
        case .cloudImage:
            return Origin(
                source: .catalog, catalogImage: matches(template.id, Pattern.catalogImage) ? template.id : nil)
        case .restoreImage: return Origin(source: .restoreImage)
        case .installationMedia, .installerDisc: return Origin(source: .disc)
        case .diskImage, .otherApp: return Origin(source: .import)
        }
    }

    // The SHA-256 of a key's value alone, as the policy read it, so its words can change and its hash stays.
    public static func digest(of entry: ManagedEntry) -> String {
        let value = ManagedValueDigest(entry)
        let data = (try? JSONEncoder.sorted().encode(value)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func clamped<Value: BinaryInteger>(_ value: Value, _ range: ClosedRange<Int>) -> Int {
        Int(min(max(value, Value(range.lowerBound)), Value(range.upperBound)))
    }
}

private struct ManagedValueDigest: Encodable {
    var allowed: Bool?
    var egress: EgressMode?
    var rules: [String]?
    var folder: String?
    var count: Int?
    var repositories: [String]?
    var keys: [String]?
    var team: String?

    init(_ entry: ManagedEntry) {
        allowed = entry.allowed
        egress = entry.egress
        rules = entry.rules
        folder = entry.folder
        count = entry.count
        repositories = entry.repositories
        keys = entry.keys
        team = entry.team
    }
}

// Where an install stands with its team: what the service last answered and when the last report went, which the login
// job, Settings and `osmates account` read (ADR-0239 point 8).
public struct TeamMacReportState: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable, CaseIterable {
        // Until an admin of the team approves the install.
        case waiting
        case active
        // The team no longer takes this install's reports. It asks again only for another team or after the next
        // sign-in.
        case removed
        // The service refused the request, for `refusal`; the next round asks again.
        case refused
    }

    public enum Refusal: String, Codable, Hashable, Sendable, CaseIterable {
        // The service takes no report, or none under this build's notice.
        case service
        // The team takes no report from its Macs.
        case team
        // The account holds no seat in the team.
        case seat
        // The team's plan doesn't include its Macs.
        case plan
    }

    public var team: AccountTeamID
    // As the account service names it, at most 100 characters.
    public var teamName: String?
    public var status: Status
    public var refusal: Refusal?
    // The notice the request carried.
    public var noticeVersion: String?
    public var lastReport: Date?
    // The report the service last took, by its `id`.
    public var sentReport: String?
    // The service's next_report_after: no report goes much before it.
    public var nextReport: Date?

    public init(
        team: AccountTeamID, teamName: String? = nil, status: Status, refusal: Refusal? = nil,
        noticeVersion: String? = nil, lastReport: Date? = nil, sentReport: String? = nil, nextReport: Date? = nil
    ) {
        self.team = team
        self.teamName = teamName.map { String($0.prefix(100)) }
        self.status = status
        self.refusal = refusal
        self.noticeVersion = noticeVersion
        self.lastReport = lastReport.map(MachineConfiguration.wholeSeconds)
        self.sentReport = sentReport
        self.nextReport = nextReport.map(MachineConfiguration.wholeSeconds)
    }

    // An install the team approved, which the login job starts osmatesd for.
    public var isApproved: Bool { status == .active }
}

// What Settings > Account and `osmates account` show of this install's report to its team (ADR-0239 point 15).
public struct TeamMacReportView: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        // Made now to show what a report holds; it is not kept or sent.
        case preview
        // Waiting to be sent.
        case pending
        // The last report the service took.
        case sent
    }

    // The team the organization's OrganizationTeam names; nil when it names none.
    public var team: AccountTeamID?
    public var state: TeamMacReportState?
    public var report: TeamMacReport?
    public var kind: Kind?

    public init(
        team: AccountTeamID? = nil, state: TeamMacReportState? = nil, report: TeamMacReport? = nil, kind: Kind? = nil
    ) {
        self.team = team
        self.state = state
        self.report = report
        self.kind = report == nil ? nil : kind
    }

    public static let none = TeamMacReportView()

    // The state, while it is the named team's.
    public var standing: TeamMacReportState? {
        guard let state, state.team == team else { return nil }
        return state
    }
}
