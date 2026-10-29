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
    public static let maximumWait = Duration.seconds(30)

    // A machine's name or identifier, also once it is deleted.
    public var machine: String?
    // A session as records name it, `<pid>@<start>`.
    public var session: String?
    public var since: Date?
    // A forward page ends at the first record past it.
    public var until: Date?
    public var seqs: ClosedRange<UInt64>?
    public var after: AuditCursor?
    // From the trail's end backward, before `before` when it is set (ADR-0107 point 8).
    public var newestFirst: Bool
    public var before: AuditCursor?
    // A forward page after `after` that finds nothing waits this long for a record.
    public var wait: Duration
    public var limit: Int

    public init(
        machine: String? = nil, session: String? = nil, since: Date? = nil, until: Date? = nil,
        seqs: ClosedRange<UInt64>? = nil, after: AuditCursor? = nil, newestFirst: Bool = false,
        before: AuditCursor? = nil, wait: Duration = .zero, limit: Int = maximumLimit
    ) {
        self.machine = machine
        self.session = session
        self.since = since
        self.until = until
        self.seqs = seqs
        self.after = after
        self.newestFirst = newestFirst
        self.before = before
        self.wait = wait
        self.limit = limit
    }
}

// A line of the trail and where the next read starts.
public struct AuditCursor: Codable, Hashable, Sendable {
    public var file: String
    public var line: Int
    // The byte after the line's `\n` as an `after`, the line's first byte as a `before`.
    public var offset: UInt64

    public init(file: String, line: Int, offset: UInt64) {
        self.file = file
        self.line = line
        self.offset = offset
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
    // The trail's last line when the page read up to it, where a forward page that waits goes on.
    public var end: AuditCursor?

    public init(entries: [AuditEntry], next: AuditCursor?, end: AuditCursor? = nil) {
        self.entries = entries
        self.next = next
        self.end = end
    }
}

// A machine as the trail knows it, deleted or not.
public struct AuditedMachine: Codable, Hashable, Sendable, Identifiable {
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
