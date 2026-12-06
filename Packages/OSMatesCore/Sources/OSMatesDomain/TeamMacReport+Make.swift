import CryptoKit
import Foundation

extension TeamMacReport {
    // What a report is made of: osmatesd's own records, and nothing a guest reported (ADR-0239 point 7).
    public struct Records: Sendable {
        public var team: AccountTeamID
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
            team: AccountTeamID, now: Date, build: EditionBuild, entitlement: Entitlement, host: HostDescription,
            libraryFree: UInt64?, secureEnclave: Bool, policy: ManagedPolicy, auditExport: AuditExportScheduleStatus?,
            machines: [MachineConfiguration]
        ) {
            self.team = team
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
    // ties it to no other team.
    public static func make(
        from records: Records, key: SymmetricKey, id: String = UUID().uuidString.lowercased()
    ) -> TeamMacReport {
        let kept = records.machines.filter { !$0.isEphemeral }
        let machines = kept.map { machine(of: $0, key: key, policy: records.policy) }.sorted { $0.id < $1.id }
        let omitted = machines.count - maximumMachines
        return TeamMacReport(
            id: id, team: records.team, day: ReportDay.text(records.now),
            app: App(
                version: records.build.version, channel: ReportChannel(infoPlistValue: records.build.channel),
                edition: records.entitlement.edition, basis: records.entitlement.basis),
            mac: mac(of: records),
            policy: Policy(
                keys: records.policy.entries.map { Policy.Key(key: $0.key, sha256: digest(of: $0)) },
                problems: min(records.policy.problems.count, Limits.problems.upperBound)),
            auditExport: auditExport(of: records.auditExport),
            ephemeralMachines: min(records.machines.count - kept.count, Limits.count.upperBound),
            machines: Array(machines.prefix(maximumMachines)),
            omittedMachines: omitted > 0 ? min(omitted, Limits.count.upperBound) : nil)
    }

    static func mac(of records: Records) -> Mac {
        let version = MacOSVersion(records.host.macOS).map { $0.components.prefix(3).map(String.init) }
        let gigabytes = records.libraryFree.map { Int(min($0 / 10_000_000_000, 100_000)) * 10 }
        return Mac(
            macOS: version?.joined(separator: ".") ?? records.host.macOS, model: records.host.model,
            memoryGiB: Int(min(records.host.memory >> 30, UInt64(Limits.memoryGiB.upperBound))),
            libraryFreeGB: gigabytes, secureEnclave: records.secureEnclave)
    }

    // The last run's day and outcome, only while a folder is set.
    static func auditExport(of status: AuditExportScheduleStatus?) -> AuditExport? {
        guard let status, status.folder != nil, let last = status.last else { return nil }
        return AuditExport(day: ReportDay.text(last.time), outcome: last.outcome)
    }

    static func machine(of machine: MachineConfiguration, key: SymmetricKey, policy: ManagedPolicy) -> Machine {
        Machine(
            id: identifier(of: machine.id, key: key), system: machine.operatingSystem, version: version(of: machine),
            source: source(of: machine, policy: policy), egress: policy.narrowed(machine.egress ?? .open).mode,
            shares: !machine.shares.isEmpty && policy.allows(.allowShares),
            clipboard: policy.allows(.allowClipboard) ? machine.clipboard : .off, preset: machine.preset,
            cpus: min(max(machine.cpuCount, Limits.cpus.lowerBound), Limits.cpus.upperBound),
            memory: min(machine.memorySize, Limits.machineMemory.upperBound),
            disk: min(machine.diskSize, Limits.disk.upperBound))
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
        return candidates.first { (try? match($0, Pattern.version, "")) != nil }
    }

    // What the machine was made from. A registry's reference and signer go only for a repository the organization
    // names; a catalog's ID only for a template OSMates ships.
    static func source(of machine: MachineConfiguration, policy: ManagedPolicy) -> Source {
        let template = machine.source.flatMap { MachineTemplate.named($0.image) }
        if let pulled = machine.pulledFrom {
            guard let reference = try? RegistryReference(parsing: pulled.reference),
                policy.imageRepositories?.contains(where: {
                    $0.registry == reference.registry && $0.repository == reference.repository
                }) == true
            else { return Source(kind: .registry) }
            let named = "\(reference.registry)/\(reference.repository)@\(pulled.digest)"
            guard (try? match(named, Pattern.reference, "")) != nil, named.count <= Limits.reference else {
                return Source(kind: .registry)
            }
            let signer = pulled.signedBy.flatMap { (try? match($0, Pattern.sha256, "")) != nil ? $0 : nil }
            return Source(kind: .registry, image: template?.id, reference: named, signer: signer)
        }
        if machine.imported != nil {
            return Source(kind: .otherApp, image: template?.id)
        }
        guard let template else { return Source(kind: .other) }
        let kind: Source.Kind =
            switch template.source {
            case .cloudImage: .catalog
            case .restoreImage: .restoreImage
            case .installationMedia, .installerDisc: .disc
            case .diskImage: .diskImage
            case .otherApp: .otherApp
            }
        return Source(kind: kind, image: template.id)
    }

    // The SHA-256 of a key's value alone, as the policy read it, so its words can change and its hash stays.
    public static func digest(of entry: ManagedEntry) -> String {
        let value = ManagedValueDigest(entry)
        let data = (try? JSONEncoder.sorted().encode(value)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

    init(_ entry: ManagedEntry) {
        allowed = entry.allowed
        egress = entry.egress
        rules = entry.rules
        folder = entry.folder
        count = entry.count
        repositories = entry.repositories
        keys = entry.keys
    }
}

// Where an install stands with its team: what the service last answered and when the last report went, which the login
// job and Settings read (ADR-0239 point 8).
public struct TeamMacReportState: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable, CaseIterable {
        case waiting, active, removed
    }

    public var team: AccountTeamID
    public var status: Status
    public var lastReport: Date?
    // The service's next_report_after: no report goes before it.
    public var nextReport: Date?

    public init(team: AccountTeamID, status: Status, lastReport: Date? = nil, nextReport: Date? = nil) {
        self.team = team
        self.status = status
        self.lastReport = lastReport.map(MachineConfiguration.wholeSeconds)
        self.nextReport = nextReport.map(MachineConfiguration.wholeSeconds)
    }

    // An install the team approved, which the login job starts osmatesd for.
    public var isApproved: Bool { status == .active }
}
