import Foundation
import OSMatesDomain

// Reading recordings, for the app and the command line only, in pages (ADR-0101 point 14).
public protocol RecordingService: Sendable {
    // A machine's name or identifier, also once it is deleted; nil for every recording.
    func recordings(machine: String?) async throws -> [RecordingSummary]
    func recordingIndex(_ query: RecordingIndexQuery) async throws -> RecordingIndexPage
}

public struct RecordingSummary: Codable, Hashable, Sendable, Identifiable {
    public var id: RecordingID
    public var machine: VirtualMachineID
    public var name: String
    public var client: String?
    public var session: String?
    public var opened: Date
    public var closed: Date?
    public var reason: RecordingCloseReason?
    public var calls: Int?
    public var bytes: UInt64
    public var folder: URL

    public init(
        id: RecordingID, machine: VirtualMachineID, name: String, client: String? = nil, session: String? = nil,
        opened: Date, closed: Date? = nil, reason: RecordingCloseReason? = nil, calls: Int? = nil, bytes: UInt64,
        folder: URL
    ) {
        self.id = id
        self.machine = machine
        self.name = name
        self.client = client
        self.session = session
        self.opened = opened
        self.closed = closed
        self.reason = reason
        self.calls = calls
        self.bytes = bytes
        self.folder = folder
    }

    public var isOpen: Bool { closed == nil }
}

// A page of a recording's index, read by line count, within the trail's page bounds.
public struct RecordingIndexQuery: Codable, Hashable, Sendable {
    public static let maximumLimit = 1000
    public static let maximumBytes = 4 << 20

    public var id: RecordingID
    // How many lines were read before.
    public var after: Int
    public var limit: Int

    public init(id: RecordingID, after: Int = 0, limit: Int = maximumLimit) {
        self.id = id
        self.after = after
        self.limit = limit
    }
}

public struct RecordingIndexPage: Codable, Hashable, Sendable {
    // Whole lines without their `\n`.
    public var lines: [Data]
    public var folder: URL
    public var isOpen: Bool
    // The `after` of the next page, nil at the index's end.
    public var next: Int?

    public init(lines: [Data], folder: URL, isOpen: Bool, next: Int?) {
        self.lines = lines
        self.folder = folder
        self.isOpen = isOpen
        self.next = next
    }
}
