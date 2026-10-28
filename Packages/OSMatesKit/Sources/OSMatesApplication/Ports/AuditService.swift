import Foundation
import OSMatesDomain

// Reading and checking the trail, for the app and the command line only (ADR-0098 point 10).
public protocol AuditService: Sendable {
    func auditRecords(_ query: AuditQuery) async throws -> AuditPage
    func auditMachines() async throws -> [AuditedMachine]
    func verifyAudit() async throws -> AuditVerification
}

public struct AuditQuery: Codable, Hashable, Sendable {
    public static let maximumLimit = 1000
    public static let maximumBytes = 4 << 20

    // A machine's name or identifier, also once it is deleted.
    public var machine: String?
    // A session as records name it, `<pid>@<start>`.
    public var session: String?
    public var since: Date?
    public var seqs: ClosedRange<UInt64>?
    public var after: AuditCursor?
    public var limit: Int

    public init(
        machine: String? = nil, session: String? = nil, since: Date? = nil, seqs: ClosedRange<UInt64>? = nil,
        after: AuditCursor? = nil, limit: Int = maximumLimit
    ) {
        self.machine = machine
        self.session = session
        self.since = since
        self.seqs = seqs
        self.after = after
        self.limit = limit
    }
}

// The line after which a page goes on.
public struct AuditCursor: Codable, Hashable, Sendable {
    public var file: String
    public var line: Int

    public init(file: String, line: Int) {
        self.file = file
        self.line = line
    }
}

// The trail's own lines, without their `\n`.
public struct AuditEntry: Codable, Hashable, Sendable {
    public var file: String
    public var line: Int
    public var text: String

    public init(file: String, line: Int, text: String) {
        self.file = file
        self.line = line
        self.text = text
    }
}

public struct AuditPage: Codable, Hashable, Sendable {
    public var entries: [AuditEntry]
    public var next: AuditCursor?

    public init(entries: [AuditEntry], next: AuditCursor?) {
        self.entries = entries
        self.next = next
    }
}

// A machine as the trail knows it, deleted or not.
public struct AuditedMachine: Codable, Hashable, Sendable {
    public var id: VirtualMachineID
    public var names: [String]
    public var origin: String?
    public var isEphemeral: Bool
    public var creator: String?
    public var created: String?
    public var deleted: String?
    public var records: Int

    public init(
        id: VirtualMachineID, names: [String] = [], origin: String? = nil, isEphemeral: Bool = false,
        creator: String? = nil, created: String? = nil, deleted: String? = nil, records: Int = 0
    ) {
        self.id = id
        self.names = names
        self.origin = origin
        self.isEphemeral = isEphemeral
        self.creator = creator
        self.created = created
        self.deleted = deleted
        self.records = records
    }
}
