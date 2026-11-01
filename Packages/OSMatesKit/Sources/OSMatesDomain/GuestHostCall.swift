import Foundation

// A program's request in the guest, which the agent queued and the worker relays to osmatesd (ADR-0131).
public struct GuestHostCallID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    // 32 hexadecimal digits, as the agent picks them.
    public init?(_ text: String) {
        guard text.utf8.count == 32, text.allSatisfy(\.isHexDigit) else { return nil }
        rawValue = text.lowercased()
    }

    public var description: String { rawValue }
}

public enum GuestHostAction: Codable, Hashable, Sendable {
    case status
    case list
    case snapshot(name: String?, memory: Bool)
    case revert(snapshot: String)
    case restart

    public var verb: String {
        switch self {
        case .status: "status"
        case .list: "list"
        case .snapshot: "snapshot"
        case .revert: "revert"
        case .restart: "restart"
        }
    }

    // The trail records these, and only with the switch on.
    public var changesTheMachine: Bool {
        switch self {
        case .status, .list: false
        case .snapshot, .revert, .restart: true
        }
    }
}

// Who asked in the guest, as the agent read it from the kernel: escaped and cut, since the guest named it.
public struct GuestCaller: Codable, Hashable, Sendable {
    public static let maximumBytes = 256

    public var account: String
    // A uid, or a Windows SID.
    public var accountID: String
    public var processID: UInt32
    public var image: String
    public var isAdministrator: Bool

    public init(account: String, accountID: String, processID: UInt32, image: String, isAdministrator: Bool) {
        self.account = Self.bounded(account)
        self.accountID = Self.bounded(accountID)
        self.processID = processID
        self.image = Self.bounded(image)
        self.isAdministrator = isAdministrator
    }

    static func bounded(_ text: String) -> String {
        GuestText.cut(GuestText.escaped(text), maximumBytes: maximumBytes).text
    }

    // osmates-tool (4120)
    public var process: String {
        image.isEmpty ? "process \(processID)" : "\(image) (\(processID))"
    }
}

public struct GuestHostCall: Codable, Hashable, Sendable {
    public var id: GuestHostCallID
    public var action: GuestHostAction
    public var caller: GuestCaller

    public init(id: GuestHostCallID, action: GuestHostAction, caller: GuestCaller) {
        self.id = id
        self.action = action
        self.caller = caller
    }

    // The agent's values as they came. Out of shape is a broken or hostile agent: the connection closes.
    public init(
        wireID: String, action: String, name: String?, memory: Bool?, snapshot: String?, account: String,
        accountID: String, processID: UInt32, image: String, isAdministrator: Bool
    ) throws(GuestHostCallError) {
        guard let id = GuestHostCallID(wireID) else { throw .outOfShape("an id that is not 32 hexadecimal digits") }
        for (what, value) in [("an account", account), ("an account's id", accountID), ("a program", image)]
        where value.utf8.count > GuestCaller.maximumBytes {
            throw .outOfShape("\(what) longer than \(GuestCaller.maximumBytes) bytes")
        }
        let parsed: GuestHostAction
        switch action {
        case "status", "list", "restart":
            guard name == nil, memory == nil, snapshot == nil else { throw .outOfShape("\(action) with params") }
            parsed = action == "status" ? .status : action == "list" ? .list : .restart
        case "snapshot":
            guard snapshot == nil else { throw .outOfShape("a snapshot with a snapshot to revert to") }
            if let name {
                try Self.check(name)
            }
            parsed = .snapshot(name: name, memory: memory ?? false)
        case "revert":
            guard name == nil, memory == nil, let snapshot else { throw .outOfShape("a revert without its snapshot") }
            try Self.check(snapshot)
            parsed = .revert(snapshot: snapshot)
        default:
            throw .outOfShape("an action OSMates does not know")
        }
        self.init(
            id: id, action: parsed,
            caller: GuestCaller(
                account: account, accountID: accountID, processID: processID, image: image,
                isAdministrator: isAdministrator))
    }

    // 1 to 100 characters with no control, bidirectional or tag characters, as the agent checks too. Characters are
    // Unicode scalars, as the agent counts them: one letter with any number of combining marks is a single Character.
    public static func check(_ name: String) throws(GuestHostCallError) {
        let count = name.unicodeScalars.count
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, count <= SnapshotRecord.maximumNameLength
        else { throw .outOfShape("a name of \(count) characters") }
        guard !name.unicodeScalars.contains(where: isHidden) else {
            throw .outOfShape("a name with control, bidirectional or tag characters")
        }
    }

    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
            || [0x061C, 0x200E, 0x200F].contains(scalar.value)
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
            || (0xE0000...0xE007F).contains(scalar.value)
    }
}

public enum GuestHostCallError: Error, Equatable, Sendable, CustomStringConvertible {
    case outOfShape(String)

    public var description: String {
        switch self {
        case .outOfShape(let what): "The agent relayed \(what)."
        }
    }
}

// A guest snapshot as the guest sees it.
public struct GuestSnapshotEntry: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var takenAt: Date
    public var contents: String
    public var account: String?

    public init(_ record: SnapshotRecord) {
        id = record.id
        name = record.name
        takenAt = record.createdAt
        contents = record.contents
        if case .guest(let account) = record.origin {
            self.account = account
        }
    }
}

// What the guest's program gets back beside OSMates' words.
public struct GuestHostResult: Codable, Hashable, Sendable {
    public var allowed: Bool?
    public var notice: GuestNotice?
    public var snapshots: [GuestSnapshotEntry]?
    public var snapshot: GuestSnapshotEntry?
    public var deleted: [GuestSnapshotEntry]?

    public init(
        allowed: Bool? = nil, notice: GuestNotice? = nil, snapshots: [GuestSnapshotEntry]? = nil,
        snapshot: GuestSnapshotEntry? = nil, deleted: [GuestSnapshotEntry]? = nil
    ) {
        self.allowed = allowed
        self.notice = notice
        self.snapshots = snapshots
        self.snapshot = snapshot
        self.deleted = deleted
    }
}

// osmatesd's answer, in English, which the agent prints as it came (ADR-0104): exit 0 done or accepted, 1 refused.
public struct GuestHostAnswer: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable {
        case done, refused
    }

    public var status: Status
    public var message: String
    public var result: GuestHostResult?

    public init(_ status: Status, _ message: String, result: GuestHostResult? = nil) {
        self.status = status
        self.message = message
        self.result = result
    }

    public static func refused(_ message: String) -> GuestHostAnswer {
        GuestHostAnswer(.refused, message)
    }
}

// The machine's latest revert, whoever asked, and the latest restart its guest asked for (ADR-0131 point 11).
public struct GuestNotice: Codable, Hashable, Sendable {
    public struct Revert: Codable, Hashable, Sendable {
        public enum Who: String, Codable, Hashable, Sendable, CaseIterable {
            case person, agent, guest
        }

        public var snapshot: UUID?
        public var name: String?
        public var takenAt: Date?
        public var includesMemory: Bool
        public var at: Date
        public var by: Who?
        // False once the guest's memory came back; true when it booted from the disk.
        public var booted: Bool
        // Why memory did not load.
        public var reason: String?

        public init(
            snapshot: UUID?, name: String?, takenAt: Date?, includesMemory: Bool, at: Date, by: Who?, booted: Bool,
            reason: String? = nil
        ) {
            self.snapshot = snapshot
            self.name = name
            self.takenAt = takenAt.map(Self.whole)
            self.includesMemory = includesMemory
            self.at = Self.whole(at)
            self.by = by
            self.booted = booted
            self.reason = reason
        }

        public init(_ record: SnapshotRecord, at: Date, by: Who, bootedBecause reason: String? = nil) {
            self.init(
                snapshot: record.id, name: record.name, takenAt: record.createdAt,
                includesMemory: record.includesMemory,
                at: at, by: by, booted: !record.includesMemory || reason != nil, reason: reason)
        }

        static func whole(_ date: Date) -> Date {
            Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        }
    }

    public struct Restart: Codable, Hashable, Sendable {
        public var at: Date

        public init(at: Date) {
            self.at = Revert.whole(at)
        }
    }

    public var sequence: UInt64
    public var revert: Revert?
    public var restart: Restart?

    public init(sequence: UInt64 = 0, revert: Revert? = nil, restart: Restart? = nil) {
        self.sequence = sequence
        self.revert = revert
        self.restart = restart
    }

    public func reverted(_ revert: Revert) -> GuestNotice {
        GuestNotice(sequence: sequence + 1, revert: revert, restart: restart)
    }

    public func restarted(at date: Date) -> GuestNotice {
        GuestNotice(sequence: sequence + 1, revert: revert, restart: Restart(at: date))
    }

    // Memory that did not load: the guest booted from the disk.
    public func booted(because reason: String) -> GuestNotice {
        var notice = self
        notice.revert?.booted = true
        notice.revert?.reason = reason
        return notice
    }

    // With the switch off the guest learns only that and when the machine was reverted, and whether memory came back:
    // no snapshot's id or name, no time it was taken and nobody who asked.
    public func forGuest(allowed: Bool) -> GuestNotice {
        guard !allowed else { return self }
        return GuestNotice(
            sequence: sequence,
            revert: revert.map {
                Revert(
                    snapshot: nil, name: nil, takenAt: nil, includesMemory: $0.includesMemory, at: $0.at, by: nil,
                    booted: $0.booted)
            })
    }

    // The lines `osmates-agent host status` prints, in the Mac's time zone.
    public func lines(allowed: Bool) -> [String] {
        var lines = [
            allowed
                ? "OSMates lets programs in this machine ask for snapshots, reverts and restarts."
                : "OSMates does not let programs in this machine ask for snapshots."
        ]
        if let revert {
            lines.append(Self.line(of: revert, allowed: allowed))
        }
        if allowed, let restart {
            lines.append("Restarted at \(Self.time(restart.at)) by a program in this machine.")
        }
        return lines
    }

    // The words a notice that ends a waiting request gives.
    public var message: String {
        revert.map { Self.line(of: $0, allowed: $0.snapshot != nil) } ?? "OSMates reverted this machine."
    }

    private static func line(of revert: Revert, allowed: Bool) -> String {
        let memory =
            revert.booted ? (revert.includesMemory ? "memory that did not load" : "disk only") : "memory and disk"
        guard allowed, let name = revert.name else {
            return "The machine was reverted at \(time(revert.at)), \(memory)."
        }
        let id = revert.snapshot.map { " (\($0.uuidString.prefix(4).lowercased())…)" } ?? ""
        let taken = revert.takenAt.map { ", taken \(day($0)) \(time($0))" } ?? ""
        let who =
            switch revert.by {
            case .person: " by the person"
            case .agent: " by an agent"
            case .guest: " by a program in this machine"
            case nil: ""
            }
        let reason = revert.reason.map { " Its memory did not load: \($0)" } ?? ""
        return "Reverted to \(name)\(id)\(taken), \(memory), at \(time(revert.at))\(who).\(reason)"
    }

    private static func day(_ date: Date) -> String {
        date.formatted(
            Date.VerbatimFormatStyle(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)", timeZone: .current,
                calendar: Calendar(identifier: .gregorian)))
    }

    private static func time(_ date: Date) -> String {
        date.formatted(
            Date.VerbatimFormatStyle(
                format:
                    "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                timeZone: .current, calendar: Calendar(identifier: .gregorian)))
    }
}

// The worker relays at most 10 calls a minute per machine: a bucket of 10, one back every 6 seconds. Refusals are
// counted and summed up at most once a minute (ADR-0131 point 13).
public struct GuestCallRate: Sendable {
    public static let capacity = 10
    public static let refill = Duration.seconds(6)

    private var tokens: Int
    private var refilledAt: ContinuousClock.Instant
    private var tally = GuestCallTally()

    public init(at now: ContinuousClock.Instant) {
        tokens = Self.capacity
        refilledAt = now
    }

    // Nil when the call may go; otherwise how long until one may.
    public mutating func take(at now: ContinuousClock.Instant) -> Duration? {
        refill(at: now)
        guard tokens > 0 else {
            tally.count(at: now)
            return Self.refill - (now - refilledAt)
        }
        tokens -= 1
        return nil
    }

    private mutating func refill(at now: ContinuousClock.Instant) {
        guard tokens < Self.capacity else {
            refilledAt = now
            return
        }
        let earned = Int((now - refilledAt) / Self.refill)
        guard earned > 0 else { return }
        tokens = min(Self.capacity, tokens + earned)
        refilledAt = tokens == Self.capacity ? now : refilledAt + Self.refill * earned
    }

    // The refusals to record now, at most once a minute.
    public mutating func summary(at now: ContinuousClock.Instant) -> Int? {
        tally.summary(at: now)
    }
}

// Refusals counted and recorded at most once a minute: one record a minute after the first, with the count.
public struct GuestCallTally: Sendable {
    public static let every = Duration.seconds(60)

    private var counted = 0
    private var since: ContinuousClock.Instant?

    public init() {}

    public mutating func count(at now: ContinuousClock.Instant) {
        if counted == 0 {
            since = now
        }
        counted += 1
    }

    // The count once `every` passed since the first it counted, then nothing until the next.
    public mutating func summary(at now: ContinuousClock.Instant, every: Duration = every) -> Int? {
        guard counted > 0, let since, now - since >= every else { return nil }
        defer {
            counted = 0
            self.since = nil
        }
        return counted
    }
}

// A snapshot programs ask for needs the library's volume to keep ADR-0073's floor beside what the machine's root disk
// takes now and, with memory, its memory file: a new snapshot can come to hold at most the blocks its disk holds now.
public struct GuestSnapshotRoom: Hashable, Sendable {
    public var free: UInt64
    public var floor: UInt64
    public var allocated: UInt64
    public var memory: UInt64?

    public init(free: UInt64, floor: UInt64 = HostRoom.toRun, allocated: UInt64, memory: UInt64? = nil) {
        self.free = free
        self.floor = floor
        self.allocated = allocated
        self.memory = memory
    }

    public var needed: UInt64 {
        floor + allocated + (memory ?? 0)
    }

    // Nil when there is room.
    public func refusal(of machine: String) -> String? {
        guard free < needed else { return nil }
        let memory = self.memory.map { " and its memory (\(DiskGrowth.spoken($0)))" } ?? ""
        return "The Mac has \(DiskGrowth.spoken(free)) free. A snapshot that programs in \(machine) ask for needs room "
            + "for \(machine)'s disk as it is now (\(DiskGrowth.spoken(allocated)))\(memory) beside the "
            + "\(DiskGrowth.spoken(floor)) that starts need, so OSMates did not take it."
    }
}
