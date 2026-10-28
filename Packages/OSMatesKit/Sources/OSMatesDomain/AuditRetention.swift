import Foundation

// What a file of the trail holds, read from its first line and its last.
public struct AuditFileSummary: Codable, Hashable, Sendable {
    public var name: String
    public var size: UInt64
    public var first: UInt64?
    public var last: UInt64?
    public var lastHash: String?
    public var lastTime: Date?
    public var modified: Date?

    public init(
        name: String, size: UInt64, first: UInt64? = nil, last: UInt64? = nil, lastHash: String? = nil,
        lastTime: Date? = nil, modified: Date? = nil
    ) {
        self.name = name
        self.size = size
        self.first = first
        self.last = last
        self.lastHash = lastHash
        self.lastTime = lastTime
        self.modified = modified
    }
}

// How long the trail keeps its files, when a file ends, and when osmatesd logs its head (ADR-0098 points 5, 8 and 9).
public struct AuditRetention: Sendable {
    public var age: TimeInterval
    public var cap: UInt64
    // Never removed for the cap: the last 14 days, the span of an agent's recordings (SF-08).
    public var spared: TimeInterval
    public var fileSize: UInt64
    public var headInterval: TimeInterval
    public var headRecords: Int

    public init(
        age: TimeInterval = 90 * 24 * 60 * 60, cap: UInt64 = 1 << 30, spared: TimeInterval = AuditChain.spared,
        fileSize: UInt64 = 64 << 20, headInterval: TimeInterval = 60, headRecords: Int = 1000
    ) {
        self.age = age
        self.cap = cap
        self.spared = spared
        self.fileSize = fileSize
        self.headInterval = headInterval
        self.headRecords = headRecords
    }

    // Oldest first: files past `age` after their last record, then, while the trail is past `cap`, the oldest whose
    // last record is older than `spared`. Never the current file. A file without a record, such as one a crash left
    // empty, ages from its last change.
    public func expired(_ files: [AuditFileSummary], current: String, now: Date) -> [(file: String, reason: String)] {
        let ordered = AuditFile.ordered(files.map(\.name)).compactMap { name in files.first { $0.name == name } }
        var total = files.reduce(UInt64(0)) { $0 + $1.size }
        var result: [(file: String, reason: String)] = []
        for file in ordered where file.name != current {
            let idle = (file.lastTime ?? file.modified).map { now.timeIntervalSince($0) } ?? 0
            if idle > age {
                result.append((file.name, "older than \(Int(age / 86_400)) days"))
            } else if total > cap, idle > spared {
                result.append(
                    (file.name, "the trail passed " + (cap >= 1 << 30 ? "\(cap >> 30) GiB" : "\(cap >> 20) MiB")))
            } else {
                continue
            }
            total -= min(total, file.size)
        }
        return result
    }

    public func headDue(sinceHead records: Int, lastHead: Date, now: Date) -> Bool {
        records >= headRecords || (records > 0 && now.timeIntervalSince(lastHead) >= headInterval)
    }

    public func rotates(file started: Date, size: UInt64, now: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return size >= fileSize || !calendar.isDate(started, inSameDayAs: now)
    }
}
