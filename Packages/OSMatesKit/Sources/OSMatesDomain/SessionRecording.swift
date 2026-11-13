import Foundation

// Whether osmatesd records agents' sessions on a machine (ADR-0101 point 2).
public enum RecordingSetting: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    // Screens, trees and program output.
    case on
    // And a video of the display while the agent holds the machine (point 13).
    case video
    // And every input the agent sent, timed on the video, and a tree after each step (ADR-0203).
    case trajectory

    public var recordsVideo: Bool { self == .video || self == .trajectory }
    public var keepsInputs: Bool { self == .trajectory }
}

public struct RecordingID: Hashable, Sendable, Codable, LosslessStringConvertible, Comparable {
    public let rawValue: String

    public init() {
        rawValue = "rec-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(12)
    }

    public init?(_ description: String) {
        guard description.hasPrefix("rec-"), description.dropFirst(4).isASCIIHex(count: 12, allowingUppercase: false)
        else { return nil }
        rawValue = description
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = RecordingID(text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath, debugDescription: "\(text) is not a recording id."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: RecordingID, rhs: RecordingID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct RecordedMachine: Codable, Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    public var system: GuestOperatingSystem
    public var engine: VirtualMachineEngineKind
    public var width: Int?
    public var height: Int?
    public var setting: RecordingSetting
    // Its network access as the recording opened, which says what its egress log keeps (ADR-0101 point 17).
    public var egress: EgressMode?

    public init(
        id: VirtualMachineID, name: String, system: GuestOperatingSystem, engine: VirtualMachineEngineKind,
        width: Int? = nil, height: Int? = nil, setting: RecordingSetting, egress: EgressMode? = nil
    ) {
        self.id = id
        self.name = name
        self.system = system
        self.engine = engine
        self.width = width
        self.height = height
        self.setting = setting
        self.egress = egress
    }

    public init(_ configuration: MachineConfiguration) {
        self.init(
            id: configuration.id, name: configuration.name, system: configuration.operatingSystem,
            engine: configuration.engine, width: configuration.display?.width, height: configuration.display?.height,
            setting: configuration.recording ?? .off, egress: configuration.egressPolicy.mode)
    }

    public var audited: AuditMachine { AuditMachine(id: id, name: name) }

    public var egressLogging: EgressLogging? {
        egress.map { EgressLogging(engine: engine, mode: $0) }
    }
}

// What of a machine's network reaches its egress log, by its engine and network access (ADR-0086 decision 16).
public enum EgressLogging: String, Codable, Hashable, Sendable, CaseIterable {
    // Allowlist or blocked: every name and flow the filter decided.
    case traffic
    // Open on the engine: the filter keeps the traffic in memory and logs only refusals to the Mac's loopback and the
    // credential proxy's requests.
    case partial
    // Open on Virtualization.framework, whose own attachment carries the network: no frame reaches OSMates, and the
    // log keeps none of it.
    case unseen

    public init(engine: VirtualMachineEngineKind, mode: EgressMode) {
        switch (engine, mode) {
        case (_, .allowlist), (_, .blocked): self = .traffic
        case (.hypervisor, .open): self = .partial
        case (.virtualization, .open): self = .unseen
        }
    }
}

// A recording's files, by their path in its folder, and where an export puts them (ADR-0101 points 9 and 15).
public enum RecordingFiles {
    public static let index = "index.jsonl"
    // The machine's egress log lines written while the recording was open (point 17).
    public static let egress = "egress.jsonl"

    public static func screen(_ sha256: String) -> String { "screens/\(sha256).png" }
    public static func tree(_ seq: UInt64) -> String { "trees/\(seq).json" }
    public static func cast(_ job: JobID) -> String { "exec/\(job).cast" }
    public static func video(_ number: Int) -> String { "video-\(number).mp4" }
    // The inputs a trajectory recording's video `number` timed (ADR-0203).
    public static func inputs(_ number: Int) -> String { "inputs-\(number).jsonl" }

    // The number of `video-<n>.mp4`.
    public static func videoNumber(of file: String) -> Int? {
        guard file.hasPrefix("video-"), file.hasSuffix(".mp4") else { return nil }
        return Int(file.dropFirst(6).dropLast(4))
    }

    // One of the names above, as osmatesd writes them; any other name, `..` among them, is no recording's.
    public static func isOwn(_ file: String) -> Bool {
        if file == egress { return true }
        func decimal(_ text: Substring) -> Bool {
            guard let value = UInt64(text) else { return false }
            return String(value) == text
        }
        func between(_ prefix: String, _ suffix: String) -> Substring? {
            guard file.hasPrefix(prefix), file.hasSuffix(suffix),
                file.utf8.count > prefix.utf8.count + suffix.utf8.count
            else { return nil }
            return file.dropFirst(prefix.count).dropLast(suffix.count)
        }
        if let sha256 = between("screens/", ".png") { return sha256.isASCIIHex(count: 64, allowingUppercase: false) }
        if let seq = between("trees/", ".json") { return decimal(seq) }
        if let job = between("exec/job-", ".cast") { return job.isASCIIHex(count: 12, allowingUppercase: false) }
        if let number = between("video-", ".mp4") { return decimal(number) }
        if let number = between("inputs-", ".jsonl") { return decimal(number) }
        return false
    }

    public static func exported(_ file: String) -> String {
        guard let slash = file.firstIndex(of: "/") else {
            if file.hasPrefix("video-") { return "video/" + file }
            if file.hasPrefix("inputs-") { return "inputs/" + file }
            return file
        }
        let name = file[file.index(after: slash)...]
        switch file[..<slash] {
        case "screens": return "images/" + name
        case "exec": return "casts/" + name
        default: return file
        }
    }

    // Each video the index names, with the SHA-256 its end gives, nil while it is written. One that ended without a
    // SHA-256, as one that got no frame, left no file and is not among them.
    public static func videos(in index: [RecordingIndexLine]) -> [(file: String, sha256: String?)] {
        var ended: Set<String> = []
        var digests: [String: String] = [:]
        for line in index where line.type == .videoEnd {
            guard let file = line.file else { continue }
            ended.insert(file)
            if digests[file] == nil {
                digests[file] = line.sha256
            }
        }
        var named: Set<String> = []
        return index.compactMap { line in
            guard line.type == .video, let file = line.file, named.insert(file).inserted,
                !ended.contains(file) || digests[file] != nil
            else { return nil }
            return (file, digests[file])
        }
    }

    // Each inputs file the index names, with its SHA-256 and the video whose timeline it is on.
    public static func inputs(in index: [RecordingIndexLine]) -> [(file: String, sha256: String?, video: String?)] {
        var named: Set<String> = []
        return index.compactMap { line in
            guard line.type == .inputs, let file = line.file, named.insert(file).inserted else { return nil }
            return (file, line.sha256, line.video)
        }
    }

    // `egress.jsonl` with the SHA-256 its last `egress` line gives, nil when no copy wrote a line.
    public static func egressLog(in index: [RecordingIndexLine]) -> (file: String, sha256: String?)? {
        guard let last = index.last(where: { $0.type == .egress && $0.file == egress && ($0.bytes ?? 0) > 0 }) else {
            return nil
        }
        return (egress, last.sha256)
    }
}

// One pointer action of a `perform`, in display pixels: never a key or text (ADR-0101 point 3).
public struct RecordedPointer: Codable, Hashable, Sendable {
    public enum Action: String, Codable, Hashable, Sendable, CaseIterable {
        case move, click, buttonDown, buttonUp, scroll, drag
    }

    public static let maximum = 64

    public var action: Action
    public var x: Int
    public var y: Int
    public var button: MouseButton?
    public var count: Int?
    public var deltaX: Double?
    public var deltaY: Double?
    // A drag's last point and how many points its path had.
    public var endX: Int?
    public var endY: Int?
    public var points: Int?

    public init(
        action: Action, x: Int, y: Int, button: MouseButton? = nil, count: Int? = nil, deltaX: Double? = nil,
        deltaY: Double? = nil, endX: Int? = nil, endY: Int? = nil, points: Int? = nil
    ) {
        self.action = action
        self.x = x
        self.y = y
        self.button = button
        self.count = count
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.endX = endX
        self.endY = endY
        self.points = points
    }

    public static func taken(from actions: [InputAction]) -> (pointer: [RecordedPointer], more: Int) {
        let pointer = actions.compactMap(RecordedPointer.init(action:))
        return (Array(pointer.prefix(maximum)), max(pointer.count - maximum, 0))
    }

    public init?(action: InputAction) {
        switch action {
        case .press, .keyDown, .keyUp, .type, .keystrokes, .paste:
            return nil
        case .move(let point):
            self.init(action: .move, x: point.x, y: point.y)
        case .click(let point, let button, let count, _):
            self.init(action: .click, x: point.x, y: point.y, button: button, count: count)
        case .buttonDown(let button, let point):
            self.init(action: .buttonDown, x: point.x, y: point.y, button: button)
        case .buttonUp(let button, let point):
            self.init(action: .buttonUp, x: point.x, y: point.y, button: button)
        case .scroll(let point, let deltaX, let deltaY, _):
            self.init(action: .scroll, x: point.x, y: point.y, deltaX: deltaX, deltaY: deltaY)
        case .drag(let path, let button, _):
            guard let first = path.first, let last = path.last else { return nil }
            self.init(
                action: .drag, x: first.x, y: first.y, button: button, endX: last.x, endY: last.y,
                points: path.count)
        }
    }
}

public enum RecordingCloseReason: String, Codable, Hashable, Sendable, CaseIterable {
    case sessionEnded, settingOff, machineDeleted, rolled, osmatesdExit, leftOpen
}

public enum RecordingBudget: String, Codable, Hashable, Sendable, CaseIterable {
    // Screens and trees.
    case screens
    // Program output.
    case output
    case video
    // The machine's egress log lines.
    case egress
}

// A line of a recording's index; which fields it carries depends on its type (ADR-0101 point 10).
public struct RecordingIndexLine: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case open, screen, tree, input, cast, castEnd, video, videoEnd, inputs, egress, missed, capped, close
    }

    public enum Cause: String, Codable, Hashable, Sendable, CaseIterable {
        // A screenshot osmatesd gave the agent.
        case agent
        // The session's lease of the machine started.
        case lease
        // The person gave the machine back.
        case resumed
        // After a request that can change the screen.
        case after
    }

    public var type: Kind
    // RFC 3339 in UTC with milliseconds, as the trail's.
    public var time: String
    // The trail's record of the request the line belongs to.
    public var seq: UInt64?
    // open
    public var by: AuditActor?
    public var machine: RecordedMachine?
    // screen
    public var cause: Cause?
    // An agent's screenshot that stood for the after screen of this request.
    public var after: UInt64?
    public var frame: FrameID?
    // Which display, absent for display 0 (ADR-0188).
    public var display: Int?
    public var width: Int?
    public var height: Int?
    // screen, tree, castEnd, videoEnd, close; an egress line's is `egress.jsonl`'s size after its copy
    public var bytes: UInt64?
    public var sha256: String?
    // screen, tree, cast, video, videoEnd, inputs, egress: the file's path in the recording's folder.
    public var file: String?
    // inputs: the video whose timeline their times are on
    public var video: String?
    // videoEnd: when the video's first frame was taken, its time 0, RFC 3339 as `time`
    public var began: String?
    // egress: the number from 1 of the first line its copy wrote, how many, and the machine's lines it left out as no
    // egress records
    public var first: Int?
    public var lines: Int?
    public var skipped: Int?
    // input
    public var pointer: [RecordedPointer]?
    public var more: Int?
    // cast, castEnd
    public var job: JobID?
    public var seen: UInt64?
    public var kept: UInt64?
    public var removed: Int?
    // castEnd, and a videoEnd's VideoEnd
    public var end: String?
    // videoEnd, beside the size it kept as `width` and `height`; its duration in seconds
    public var frames: Int?
    public var dropped: Int?
    public var duration: Double?
    // missed
    public var what: String?
    // missed, and a close's RecordingCloseReason
    public var reason: String?
    // capped
    public var budget: RecordingBudget?
    // close
    public var calls: Int?
    public var files: Int?

    public init(type: Kind, at date: Date, seq: UInt64? = nil) {
        self.type = type
        time = AuditRecord.time(date)
        self.seq = seq
    }

    public var date: Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time)
    }

    public var closeReason: RecordingCloseReason? {
        type == .close ? reason.flatMap(RecordingCloseReason.init(rawValue:)) : nil
    }

    // The line as the index keeps it, with its `\n`.
    public var line: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self) + Data([0x0A])
        }
    }

    public static func parse(_ line: Data) throws -> RecordingIndexLine {
        try JSONDecoder().decode(RecordingIndexLine.self, from: line)
    }

    public static func open(at date: Date, seq: UInt64?, by actor: AuditActor, machine: RecordedMachine)
        -> RecordingIndexLine
    {
        var line = RecordingIndexLine(type: .open, at: date, seq: seq)
        line.by = actor
        line.machine = machine
        return line
    }

    public static func screen(
        at date: Date, seq: UInt64?, cause: Cause, after: UInt64? = nil, screenshot: Screenshot, file: String,
        sha256: String
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .screen, at: date, seq: seq)
        line.cause = cause
        line.after = after
        line.frame = screenshot.frame
        line.display = screenshot.display
        line.width = screenshot.width
        line.height = screenshot.height
        line.bytes = UInt64(screenshot.png.count)
        line.sha256 = sha256
        line.file = file
        return line
    }

    public static func tree(at date: Date, seq: UInt64, file: String, bytes: Int, sha256: String)
        -> RecordingIndexLine
    {
        var line = RecordingIndexLine(type: .tree, at: date, seq: seq)
        line.file = file
        line.bytes = UInt64(bytes)
        line.sha256 = sha256
        return line
    }

    public static func input(at date: Date, seq: UInt64, pointer: [RecordedPointer], more: Int) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .input, at: date, seq: seq)
        line.pointer = pointer
        line.more = more > 0 ? more : nil
        return line
    }

    public static func cast(at date: Date, seq: UInt64, job: JobID, file: String) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .cast, at: date, seq: seq)
        line.job = job
        line.file = file
        return line
    }

    public static func castEnd(
        at date: Date, seq: UInt64?, job: JobID, seen: UInt64, kept: UInt64, removed: Int, sha256: String,
        end: String
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .castEnd, at: date, seq: seq)
        line.job = job
        line.seen = seen
        line.kept = kept
        line.removed = removed
        line.sha256 = sha256
        line.end = end
        return line
    }

    public static func video(at date: Date, file: String) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .video, at: date)
        line.file = file
        return line
    }

    // Without the worker's summary, as when its machine stopped with it, only the file's size and digest; a video that
    // got no frame has no file.
    public static func videoEnd(
        at date: Date, file: String, end: VideoEnd, summary: VideoSummary?, bytes: UInt64?, sha256: String?
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .videoEnd, at: date)
        line.file = file
        line.end = end.rawValue
        line.frames = summary?.frames
        line.dropped = summary.flatMap { $0.dropped > 0 ? $0.dropped : nil }
        line.duration = summary?.duration
        line.width = summary?.width
        line.height = summary?.height
        line.bytes = bytes
        line.sha256 = sha256
        line.began = summary?.began
        return line
    }

    // The inputs the worker timed on a video of a trajectory recording, a line each in `file` (ADR-0203).
    public static func inputs(
        at date: Date, file: String, video: String, lines: Int, dropped: Int, bytes: UInt64, sha256: String
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .inputs, at: date)
        line.file = file
        line.video = video
        line.lines = lines
        line.dropped = dropped > 0 ? dropped : nil
        line.bytes = bytes
        line.sha256 = sha256
        return line
    }

    // A copy of the machine's egress log into `egress.jsonl`. One without `lines` gives only the file's size and SHA-256,
    // as the next osmatesd measures a recording a crash left open.
    public static func egress(
        at date: Date, seq: UInt64?, first: Int? = nil, lines: Int? = nil, skipped: Int = 0, bytes: UInt64,
        sha256: String
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .egress, at: date, seq: seq)
        line.file = RecordingFiles.egress
        line.first = first
        line.lines = lines
        line.skipped = skipped > 0 ? skipped : nil
        line.bytes = bytes
        line.sha256 = sha256
        return line
    }

    public static func missed(at date: Date, seq: UInt64?, what: String, reason: String) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .missed, at: date, seq: seq)
        line.what = what
        line.reason = reason
        return line
    }

    public static func capped(at date: Date, seq: UInt64?, budget: RecordingBudget) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .capped, at: date, seq: seq)
        line.budget = budget
        return line
    }

    public static func close(
        at date: Date, reason: RecordingCloseReason, calls: Int, files: Int, bytes: UInt64
    ) -> RecordingIndexLine {
        var line = RecordingIndexLine(type: .close, at: date)
        line.reason = reason.rawValue
        line.calls = calls
        line.files = files
        line.bytes = bytes
        return line
    }
}

// What the trail records of a recording, beside the machine's other events (ADR-0101 point 3).
public enum RecordingNote: Hashable, Sendable {
    case opened(RecordingID, machine: AuditMachine, session: String, setting: RecordingSetting)
    // A recording a crash left open has no count of its calls.
    case closed(
        RecordingID, machine: AuditMachine, reason: RecordingCloseReason, calls: Int?, files: Int, bytes: UInt64,
        sha256: String)
    case removed(RecordingID, machine: AuditMachine, reason: String)

    public var op: String {
        switch self {
        case .opened: "recordingOpened"
        case .closed: "recordingClosed"
        case .removed: "recordingRemoved"
        }
    }

    public var machine: AuditMachine {
        switch self {
        case .opened(_, let machine, _, _), .closed(_, let machine, _, _, _, _, _), .removed(_, let machine, _):
            machine
        }
    }
}

// A recording on disk, from its index's first and last lines.
public struct StoredRecording: Hashable, Sendable {
    public var id: RecordingID
    public var machine: VirtualMachineID
    public var bytes: UInt64
    public var open: RecordingIndexLine?
    // Nil while it is open, or when a crash left it so.
    public var close: RecordingIndexLine?
    // When its folder was last changed, for one whose open line is unreadable.
    public var modified: Date

    public init(
        id: RecordingID, machine: VirtualMachineID, bytes: UInt64, open: RecordingIndexLine?,
        close: RecordingIndexLine?, modified: Date
    ) {
        self.id = id
        self.machine = machine
        self.bytes = bytes
        self.open = open
        self.close = close
        self.modified = modified
    }

    public var opened: Date { open?.date ?? modified }
    public var isClosed: Bool { close != nil }
}

public enum RecordingRefusal: Hashable, Sendable {
    case capped(RecordingBudget)
    case lowRoom(free: UInt64)
}

// How long and how much recordings keep (ADR-0101 point 11), and how screens are waited for (point 5).
public struct RecordingLimits: Hashable, Sendable {
    public var age: TimeInterval
    public var screens: UInt64
    public var output: UInt64
    public var cast: UInt64
    public var video: UInt64
    public var egress: UInt64
    public var total: UInt64
    public var roll: TimeInterval
    public var rollCalls: Int
    public var still: Duration
    public var settleLimit: Duration
    public var captureLimit: Duration
    // How long a close waits for the worker to end its video.
    public var videoStopLimit: Duration
    public var freeRoom: UInt64
    public var pruneInterval: Duration

    public init(
        age: TimeInterval = 14 * 24 * 60 * 60, screens: UInt64 = 1 << 30, output: UInt64 = 512 << 20,
        cast: UInt64 = 64 << 20, video: UInt64 = 1 << 30, egress: UInt64 = 64 << 20, total: UInt64 = 10 << 30,
        roll: TimeInterval = 24 * 60 * 60, rollCalls: Int = 10_000, still: Duration = .milliseconds(300),
        settleLimit: Duration = .seconds(2), captureLimit: Duration = .seconds(2),
        videoStopLimit: Duration = .seconds(2), freeRoom: UInt64 = HostRoom.toRun,
        pruneInterval: Duration = .seconds(60 * 60)
    ) {
        self.age = age
        self.screens = screens
        self.output = output
        self.cast = cast
        self.video = video
        self.egress = egress
        self.total = total
        self.roll = roll
        self.rollCalls = rollCalls
        self.still = still
        self.settleLimit = settleLimit
        self.captureLimit = captureLimit
        self.videoStopLimit = videoStopLimit
        self.freeRoom = freeRoom
        self.pruneInterval = pruneInterval
    }

    public func budget(_ kind: RecordingBudget) -> UInt64 {
        switch kind {
        case .screens: screens
        case .output: output
        case .video: video
        case .egress: egress
        }
    }

    // Those opened `age` ago, then the oldest closed ones while all of them pass `total`; never an open one.
    public func expired(_ recordings: [StoredRecording], now: Date) -> [(id: RecordingID, reason: String)] {
        let closed = recordings.filter(\.isClosed).sorted { ($0.opened, $0.id) < ($1.opened, $1.id) }
        var removed: [(id: RecordingID, reason: String)] = []
        var gone = Set<RecordingID>()
        for recording in closed where now.timeIntervalSince(recording.opened) >= age {
            removed.append((recording.id, "age"))
            gone.insert(recording.id)
        }
        var size = recordings.filter { !gone.contains($0.id) }.reduce(UInt64(0)) { $0 + $1.bytes }
        for recording in closed where !gone.contains(recording.id) && size > total {
            removed.append((recording.id, "total"))
            size -= min(size, recording.bytes)
        }
        return removed
    }

    // Each budget stops only its kind; an unknown room lets the write go.
    public func mayWrite(_ kind: RecordingBudget, spent: UInt64, adding: UInt64, free: UInt64?) -> RecordingRefusal? {
        if spent + adding > budget(kind) {
            return .capped(kind)
        }
        if let free, free < freeRoom + adding {
            return .lowRoom(free: free)
        }
        return nil
    }

    // The next keep after a roll opens another recording.
    public func rolls(opened: Date, calls: Int, now: Date) -> Bool {
        now.timeIntervalSince(opened) >= roll || calls >= rollCalls
    }
}

extension VirtualMachineEvent.Kind {
    // What a recorder hears of: what restarts the display's frames, the machine's settings and life, and leases.
    public var concernsRecordings: Bool {
        switch self {
        case .state, .restarted, .resumedFromMemory, .created, .deleted, .settingsChanged, .controlStarted,
            .controlPaused, .controlResumed, .controlEnded, .personTookControl:
            true
        default:
            false
        }
    }

    // A frame number kept before it may name another picture after it.
    public var restartsFrames: Bool {
        switch self {
        case .state, .restarted, .resumedFromMemory: true
        default: false
        }
    }
}
