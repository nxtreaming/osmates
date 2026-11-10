import Foundation

// One line of a machine's egress log, `~/Library/Application Support/OSMates/Egress/<id>.jsonl`: what the filter
// decided for a name or a flow, a flow's end, a policy change, or how many records a limit left out (ADR-0086
// decision 16). Names and Host values come from the guest and are capped.
public struct EgressRecord: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case dns, connection, end, policy, suppressed, credential
    }

    public enum Decision: String, Codable, Hashable, Sendable, CaseIterable {
        case allowed, refused
    }

    // Where a connection's name came from.
    public enum NameSource: String, Codable, Hashable, Sendable, CaseIterable {
        case dns
        case serverName = "server_name"
        case request
    }

    public static let maximumName = 253
    public static let maximumHost = 255

    public var time: Date
    public var machine: VirtualMachineID
    public var seq: UInt64
    public var type: Kind
    public var name: String?
    public var queryType: String?
    public var answers: [String]?
    public var ttl: Int?
    public var transport: String?
    public var source: String?
    public var address: String?
    public var port: UInt16?
    public var nameSource: NameSource?
    public var decision: Decision?
    public var reason: EgressReason?
    public var rule: String?
    // Repeats of one refusal within a second, in one record.
    public var count: Int?
    public var bytesOut: UInt64?
    public var bytesIn: UInt64?
    public var duration: Milliseconds?
    public var mode: EgressMode?
    public var rules: [String]?
    public var path: EgressRunState?
    public var suppressed: Int?
    // A request through the credential proxy: never a value, a query or a body (ADR-0160).
    public var method: String?
    public var target: String?
    public var status: Int?
    public var credentials: [String]?
    public var redactions: Int?
    public var misplaced: [String]?

    public init(time: Date, machine: VirtualMachineID, seq: UInt64 = 0, type: Kind) {
        self.time = time
        self.machine = machine
        self.seq = seq
        self.type = type
    }

    public static func dns(
        _ name: String, type queryType: String, decision: Decision, reason: EgressReason, answers: [String] = [],
        ttl: Int? = nil, rule: String? = nil, machine: VirtualMachineID, at time: Date = .now
    ) -> EgressRecord {
        var record = EgressRecord(time: time, machine: machine, type: .dns)
        record.name = capped(name, at: maximumName)
        record.queryType = queryType
        record.decision = decision
        record.reason = reason
        record.answers = answers.isEmpty ? nil : answers
        record.ttl = ttl
        record.rule = rule
        return record
    }

    public static func connection(
        transport: String, source: String, address: String, port: UInt16?, name: String? = nil,
        nameSource: NameSource? = nil, decision: Decision, reason: EgressReason, rule: String? = nil,
        machine: VirtualMachineID, at time: Date = .now
    ) -> EgressRecord {
        var record = EgressRecord(time: time, machine: machine, type: .connection)
        record.transport = transport
        record.source = source
        record.address = address
        record.port = port
        record.name = name.map { capped($0, at: nameSource == .request ? maximumHost : maximumName) }
        record.nameSource = nameSource
        record.decision = decision
        record.reason = reason
        record.rule = rule
        return record
    }

    public static func policy(
        _ policy: EgressPolicy, path: EgressRunState?, machine: VirtualMachineID, at time: Date = .now
    ) -> EgressRecord {
        var record = EgressRecord(time: time, machine: machine, type: .policy)
        record.mode = policy.mode
        record.rules = policy.rules.map(\.description)
        record.path = path
        return record
    }

    // `target` is the request's path without its query, which may carry a value.
    public static func credential(
        host: CredentialHost, method: String, target: String, status: Int, credentials: [String],
        decision: Decision, reason: EgressReason, bytesOut: UInt64, bytesIn: UInt64, redactions: Int,
        misplaced: [String], machine: VirtualMachineID, at time: Date = .now
    ) -> EgressRecord {
        var record = EgressRecord(time: time, machine: machine, type: .credential)
        record.transport = "tcp"
        record.name = capped(host.name, at: maximumName)
        record.port = host.port
        record.method = capped(method, at: maximumMethod)
        record.target = capped(String(target.prefix { $0 != "?" }), at: maximumTarget)
        record.status = status
        record.credentials = credentials
        record.decision = decision
        record.reason = reason
        record.bytesOut = bytesOut
        record.bytesIn = bytesIn
        record.redactions = redactions
        record.misplaced = misplaced.isEmpty ? nil : misplaced
        return record
    }

    public static let maximumMethod = 32
    public static let maximumTarget = 512

    public static func capped(_ text: String, at limit: Int) -> String {
        text.utf8.count <= limit ? text : String(decoding: text.utf8.prefix(limit), as: UTF8.self)
    }

    // The guest's strings within the caps the filter writes them with, for a record read back from a file another
    // process may have changed.
    public var bounded: EgressRecord {
        var record = self
        let limit = type == .connection && nameSource == .request ? Self.maximumHost : Self.maximumName
        record.name = name.map { Self.capped($0, at: limit) }
        record.method = method.map { Self.capped($0, at: Self.maximumMethod) }
        record.target = target.map { Self.capped($0, at: Self.maximumTarget) }
        return record
    }

    // RFC 3339 in UTC with milliseconds, one JSON object a line.
    public func line() throws -> Data {
        var data = try Self.encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public static func decode(line: some DataProtocol) throws -> EgressRecord {
        try decoder.decode(EgressRecord.self, from: Data(line))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Self.timeFormat))
        }
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = try? Date(text, strategy: Self.timeFormat) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(text) is not a time")
            }
            return date
        }
        return decoder
    }()

    private static let timeFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)

    // What `vm logs --source egress` prints of the record.
    public var summary: String {
        let when = time.formatted(Self.timeFormat)
        switch type {
        case .dns:
            return "\(when) dns \(name ?? "") \(queryType ?? "") \(decision?.rawValue ?? "")"
                + (reason.map { " (\($0.rawValue))" } ?? "")
                + (answers.map { " " + $0.joined(separator: " ") } ?? "")
        case .connection:
            let target = (address ?? "") + (port.map { ":\($0)" } ?? "")
            return "\(when) \(transport ?? "") \(source ?? "") > \(target)" + (name.map { " \($0)" } ?? "")
                + " \(decision?.rawValue ?? "")" + (reason.map { " (\($0.rawValue))" } ?? "")
                + (count.map { $0 > 1 ? " x\($0)" : "" } ?? "")
        case .end:
            return "\(when) end \(address ?? "")" + (port.map { ":\($0)" } ?? "")
                + " out \(bytesOut ?? 0) B, in \(bytesIn ?? 0) B, \(duration?.count ?? 0) ms"
        case .policy:
            return "\(when) policy \(mode?.rawValue ?? "")" + (path.map { " \($0.rawValue)" } ?? "")
                + ((rules ?? []).isEmpty ? "" : ": " + (rules ?? []).joined(separator: ", "))
        case .suppressed:
            return "\(when) suppressed \(suppressed ?? 0) records"
        case .credential:
            let host = (name ?? "") + (port.map { ":\($0)" } ?? "")
            let used = (credentials ?? []).isEmpty ? "" : " with \((credentials ?? []).joined(separator: ", "))"
            return "\(when) credential \(method ?? "") \(host)\(target ?? "") \(status.map(String.init) ?? "")"
                + used + " \(decision?.rawValue ?? "")" + (reason.map { " (\($0.rawValue))" } ?? "")
                + ((redactions ?? 0) > 0 ? ", \(redactions ?? 0) turned back" : "")
                + ((misplaced ?? []).isEmpty ? "" : ", placeholder in \((misplaced ?? []).joined(separator: ", "))")
        }
    }
}

extension EgressRecord {
    // The rule Network Activity's Allow adds for a refused record: a name refused in DNS on its usual ports, a name on
    // the wire, the Mac's port for a `host` refusal, or an address with the flow's transport and port (ADR-0086
    // decision 15, ADR-0153). An answer refused as rebinding names a private address, which a range the person writes
    // keeps, or for the Mac's address a `host` rule; nothing reaches the Mac's loopback.
    public var allowingRule: EgressRule? {
        guard decision == .refused, reason != .rebinding, reason != .loopback else { return nil }
        let transport = transport.flatMap(EgressTransport.init(rawValue:)) ?? .tcp
        let ports = port.flatMap { PortRange($0) }.map { [$0] }
        if reason == .host {
            guard let ports else { return nil }
            return try? EgressRule(transport: transport, destination: .host, ports: ports)
        }
        if let name, let pattern = try? DomainPattern(name) {
            if type == .dns { return try? EgressRule(destination: .name(pattern)) }
            guard nameSource != nil else { return nil }
            return try? EgressRule(transport: transport, destination: .name(pattern), ports: ports)
        }
        guard let ports, let address = address.flatMap(IPAddress.init),
            let range = IPRange(address: address, prefixLength: address.bytes.count * 8)
        else { return nil }
        return try? EgressRule(transport: transport, destination: .addresses(range), ports: ports)
    }
}
