import Foundation
import OSMatesDomain

// The Domain types under the outputs whose Codable is written by hand (ADR-0130 point 4).

// One string on both surfaces, the guest's words escaped or marked (ADR-0169).
extension HostText: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: HostText { HostText() }
}

// Its surface's error object (ADR-0169).
extension Explanation: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        try types.schema(for: types.context.errorObject)
    }

    public static var schemaPlaceholder: Explanation { Explanation(problem: "") }
}

// "27.0.1": 1 to 4 numbers of at most 3 digits (ADR-0133).
extension MacOSVersion: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: MacOSVersion { known(MacOSVersion("27.0.1")) }
}

extension JobID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: JobID { known(JobID("job-000000000000")) }
}

extension ApprovalID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: ApprovalID { known(ApprovalID("apr-000000000000")) }
}

extension RecordingID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: RecordingID { known(RecordingID("rec-000000000000")) }
}

extension AccountMacID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: AccountMacID { known(AccountMacID("dev_00000000000000000000000000")) }
}

extension AccountID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: AccountID { known(AccountID("acct_00000000000000000000000000")) }
}

extension AccountTeamID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string(pattern: TeamMacReport.Pattern.team) }
    public static var schemaPlaceholder: AccountTeamID { known(AccountTeamID("team_00000000000000000000000000")) }
}

extension FrameID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: FrameID { FrameID(epoch: DisplayEpoch(rawValue: 0), number: 0) }
}

extension IPv4Address: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string(format: "ipv4") }
    public static var schemaPlaceholder: IPv4Address { IPv4Address(0) }
}

extension IPv6Address: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string(format: "ipv6") }
    public static var schemaPlaceholder: IPv6Address { .loopback }
}

extension IPv4Subnet: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: IPv4Subnet { known(IPv4Subnet("10.0.0.0/8")) }
}

extension MACAddress: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: MACAddress { known(MACAddress(bytes: [2, 0, 0, 0, 0, 0])) }
}

// `[tcp |udp ]destination[:ports]` (ADR-0086).
extension EgressRule: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: EgressRule { known(try? EgressRule("example.com")) }
}

// A line of a machine's egress log, by its type: each holds its own fields (ADR-0086 decision 16).
extension EgressRecord: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        let common: [String: JSONSchema] = [
            "time": try types.schema(for: Date.self), "machine": try types.schema(for: UUID.self), "seq": .unsigned,
        ]
        let decision = JSONSchema.enumeration(Decision.allCases.map(\.rawValue))
        let reason = JSONSchema.enumeration(EgressReason.allCases.map(\.rawValue))
        func record(_ type: Kind, _ properties: [String: JSONSchema], required: [String]) -> JSONSchema {
            .object(
                common.merging(properties) { $1 }.merging(["type": .enumeration([type.rawValue])]) { $1 },
                required: ["time", "machine", "seq", "type"] + required)
        }
        return .oneOf([
            record(
                .dns,
                [
                    "name": .string, "queryType": .string, "decision": decision, "reason": reason,
                    "answers": .array(.string), "ttl": .integer, "rule": .string,
                ], required: ["name", "queryType", "decision", "reason"]),
            record(
                .connection,
                [
                    "transport": .string, "source": .string, "address": .string, "port": .unsigned, "name": .string,
                    "nameSource": .enumeration(NameSource.allCases.map(\.rawValue)), "decision": decision,
                    "reason": reason, "rule": .string, "count": .integer,
                ], required: ["transport", "source", "address", "decision", "reason"]),
            record(
                .end,
                [
                    "transport": .string, "address": .string, "port": .unsigned, "bytesOut": .unsigned,
                    "bytesIn": .unsigned, "duration": try types.schema(for: Milliseconds.self),
                ], required: ["transport", "address", "bytesOut", "bytesIn", "duration"]),
            record(
                .policy,
                [
                    "mode": .enumeration(EgressMode.allCases.map(\.rawValue)), "rules": .array(.string),
                    "path": .enumeration(EgressRunState.allCases.map(\.rawValue)),
                ], required: ["mode", "rules"]),
            record(.suppressed, ["suppressed": .integer], required: ["suppressed"]),
            record(
                .credential,
                [
                    "transport": .string, "name": .string, "port": .unsigned, "method": .string, "target": .string,
                    "status": .integer, "credentials": .array(.string), "decision": decision, "reason": reason,
                    "bytesOut": .unsigned, "bytesIn": .unsigned, "redactions": .integer,
                    "misplaced": .array(.string),
                ],
                required: [
                    "transport", "name", "port", "method", "target", "status", "credentials", "decision", "reason",
                    "bytesOut", "bytesIn", "redactions",
                ]),
        ])
    }

    public static var schemaPlaceholder: EgressRecord {
        var record = EgressRecord(
            time: Date(timeIntervalSince1970: 0),
            machine: known(VirtualMachineID("00000000-0000-0000-0000-000000000000")),
            type: .suppressed)
        record.suppressed = 0
        return record
    }
}

// `<pid>@<start>` or `remote:<id>` (ADR-0150).
extension AgentSessionID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: AgentSessionID {
        .process(MachineOwner(processIdentifier: 1, startedAt: Date(timeIntervalSince1970: 0)))
    }
}

extension RemoteSessionID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: RemoteSessionID { known(RemoteSessionID(String(repeating: "0", count: 32))) }
}

extension RemoteTokenID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: RemoteTokenID { known(RemoteTokenID("tok-000000000000")) }
}

// `mac-` and 12 hexadecimal digits, and a device key's SHA-256 (ADR-0151).
extension RemoteDeviceID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: RemoteDeviceID { known(RemoteDeviceID("mac-000000000000")) }
}

// `grant-` and 12 hexadecimal digits (ADR-0194).
extension CloudGrantID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: CloudGrantID { known(CloudGrantID("grant-000000000000")) }
}

// `<mac>.<tailnet>.ts.net` (ADR-0174).
extension TailnetName: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: TailnetName { known(TailnetName("mac.tailnet.ts.net")) }
}

extension DeviceFingerprint: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: DeviceFingerprint {
        known(DeviceFingerprint(hex: String(repeating: "0", count: 64)))
    }
}

// `localhost` or an address.
extension ForwardTarget: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: ForwardTarget { .localhost }
}

extension GuestAgentBuild: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: GuestAgentBuild {
        known(try? GuestAgentBuild(String(repeating: "0", count: 64)))
    }
}

extension AuditToolCall: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        .object(["name": .string, "call": .string], required: ["name", "call"])
    }

    public static var schemaPlaceholder: AuditToolCall { known(AuditToolCall(name: "tool", call: "1")) }
}

// Any JSON value but null.
extension AuditValue: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        .anyOf([.boolean, .integer, .string, .array(.ref("AuditValue")), .map(.ref("AuditValue"))])
    }

    public static var schemaPlaceholder: AuditValue { .string("") }
}

func known<Value>(_ value: Value?, file: StaticString = #fileID, line: UInt = #line) -> Value {
    guard let value else { preconditionFailure("a placeholder is a valid value", file: file, line: line) }
    return value
}

// Its content as base64, and whether it came compressed; its kind is read from the content.
extension GuestUserData: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        .object(
            ["content": try types.schema(for: Data.self), "wasCompressed": .boolean],
            required: ["content", "wasCompressed"])
    }

    public static var schemaPlaceholder: GuestUserData {
        known(try? GuestUserData(content: Data("#cloud-config\n".utf8)))
    }
}

// Swift encodes a range as its two bounds.
extension ClosedRange: SchemaDescribed where Bound: BinaryInteger & Decodable {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        var schema = JSONSchema.array(Bound.isSigned ? .integer : .unsigned)
        schema.minItems = 2
        schema.maxItems = 2
        return schema
    }

    public static var schemaPlaceholder: ClosedRange<Bound> { 0...0 }
}

// An audit export's line: its header, a line of the trail as stored, or its end (ADR-0196).
extension AuditExportLine: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        .oneOf([
            try types.schema(for: AuditExportHeader.self), try types.schema(for: AuditTrailLine.self),
            try types.schema(for: AuditExportEnd.self),
        ])
    }

    public static var schemaPlaceholder: AuditExportLine {
        .end(AuditExportEnd(records: 0, chain: AuditChainSummary()))
    }
}

// A Mac's daily report to its team, written out so each string has its pattern and each number its bounds, as the
// account service checks them (ADR-0239). A test holds its properties to what the report encodes.
extension TeamMacReport: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        let sha256 = JSONSchema.string(pattern: Pattern.sha256)
        let version = JSONSchema.string(pattern: Pattern.version)
        let memory = CodingKeys.memoryGiB.stringValue
        let disk = Machine.CodingKeys.diskGiB.stringValue
        let app = JSONSchema.object(
            ["version": .string(pattern: Pattern.appVersion), "channel": try types.schema(for: Channel.self)],
            required: ["version", "channel"])
        var keys = JSONSchema.array(
            .object(
                ["name": try types.schema(for: ManagedKey.self), "value_sha256": sha256],
                required: ["name", "value_sha256"]))
        keys.maxItems = maximumKeys
        let auditExport = JSONSchema.object(
            ["last_day": .string(pattern: Pattern.day), "ok": .boolean], required: ["last_day", "ok"])
        let image = JSONSchema.object(
            [
                "repository": .string(pattern: Pattern.repository, maxLength: Limits.repository),
                "digest": .string(pattern: Pattern.digest), "signer_key_id": .string(pattern: Pattern.signerKeyID),
            ], required: ["repository", "digest"])
        let machine = JSONSchema.object(
            [
                "id": sha256, "system": try types.schema(for: System.self), "version": version,
                "source": try types.schema(for: Source.self),
                "catalog_image": .string(pattern: Pattern.catalogImage), "image": image,
                "egress": try types.schema(for: EgressMode.self), "shares": .boolean,
                "clipboard": try types.schema(for: Clipboard.self), "sandbox": try types.schema(for: Sandbox.self),
                "cpus": .bounded(Limits.cpus), "memory_mib": .bounded(Limits.memoryMiB),
                disk: .bounded(Limits.diskGiB),
            ],
            required: [
                "id", "system", "source", "egress", "shares", "clipboard", "sandbox", "cpus", "memory_mib", disk,
            ])
        var machines = JSONSchema.array(machine)
        machines.maxItems = maximumMachines
        var libraryFree = JSONSchema.bounded(Limits.libraryFreeGB)
        libraryFree.multipleOf = 10
        return .object(
            [
                "id": .string(pattern: Pattern.id), "app": app, "edition": try types.schema(for: Edition.self),
                "macos": version, "model": .string(pattern: Pattern.model), memory: .bounded(Limits.memoryGiB),
                "library_free_gb": libraryFree, "secure_enclave": .boolean, "managed_keys": keys,
                "managed_problems": .bounded(Limits.problems), "audit_export": auditExport,
                "ephemeral_machines": .bounded(Limits.ephemeralMachines), "machines": machines,
            ],
            required: [
                "id", "app", "edition", "macos", "model", memory, "library_free_gb", "secure_enclave",
                "managed_keys", "managed_problems", "ephemeral_machines", "machines",
            ])
    }

    public static var schemaPlaceholder: TeamMacReport {
        TeamMacReport(
            id: "00000000-0000-7000-8000-000000000000", app: App(version: "0.0.0", channel: .stable), edition: .team,
            macOS: "27.0", model: "Mac16,10", memoryGiB: 16, libraryFreeGB: 100, secureEnclave: true)
    }
}

extension JSONSchema {
    static func bounded<Bound: BinaryInteger>(_ range: ClosedRange<Bound>) -> JSONSchema {
        var schema = JSONSchema.integer
        schema.minimum = Int64(range.lowerBound)
        schema.maximum = Int64(range.upperBound)
        return schema
    }
}
