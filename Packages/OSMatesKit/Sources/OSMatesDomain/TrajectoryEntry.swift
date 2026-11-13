import Foundation

// Keys and text included, which the audit trail keeps only as counts (ADR-0203).
public struct TrajectoryInput: Codable, Hashable, Sendable {
    public enum Action: String, Codable, Hashable, Sendable, CaseIterable {
        case press, keyDown, keyUp, type, paste, move, click, buttonDown, buttonUp, drag, scroll
    }

    public var action: Action
    public var key: Key?
    public var modifiers: [KeyModifier]?
    public var text: String?
    public var x: Int?
    public var y: Int?
    public var button: MouseButton?
    public var count: Int?
    public var deltaX: Double?
    public var deltaY: Double?
    // A drag's points, the first one included, each as [x, y].
    public var path: [[Int]]?

    public init(action: Action) {
        self.action = action
    }

    // Nil for keystrokes, which only the worker makes of typed text.
    public init?(action input: InputAction) {
        func held(_ modifiers: Set<KeyModifier>) -> [KeyModifier]? {
            modifiers.isEmpty ? nil : modifiers.sorted { $0.rawValue < $1.rawValue }
        }
        switch input {
        case .keystrokes:
            return nil
        case .press(let keystroke):
            self.init(action: .press)
            key = keystroke.key
            modifiers = held(keystroke.modifiers)
        case .keyDown(let key):
            self.init(action: .keyDown)
            self.key = key
        case .keyUp(let key):
            self.init(action: .keyUp)
            self.key = key
        case .type(let text):
            self.init(action: .type)
            self.text = text
        case .paste(let text):
            self.init(action: .paste)
            self.text = text
        case .move(let point):
            self.init(action: .move)
            (x, y) = (point.x, point.y)
        case .click(let point, let button, let count, let modifiers):
            self.init(action: .click)
            (x, y) = (point.x, point.y)
            self.button = button
            self.count = count
            self.modifiers = held(modifiers)
        case .buttonDown(let button, let point):
            self.init(action: .buttonDown)
            (x, y) = (point.x, point.y)
            self.button = button
        case .buttonUp(let button, let point):
            self.init(action: .buttonUp)
            (x, y) = (point.x, point.y)
            self.button = button
        case .drag(let points, let button, let modifiers):
            guard let first = points.first else { return nil }
            self.init(action: .drag)
            (x, y) = (first.x, first.y)
            self.button = button
            self.modifiers = held(modifiers)
            path = points.map { [$0.x, $0.y] }
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            self.init(action: .scroll)
            (x, y) = (point.x, point.y)
            self.deltaX = deltaX
            self.deltaY = deltaY
            self.modifiers = held(modifiers)
        }
    }
}

// An input as the worker sent it to the machine, on the timeline of the video it recorded meanwhile (ADR-0203).
public struct TimedInput: Codable, Hashable, Sendable {
    // The trail's record of the request it came in.
    public var seq: UInt64?
    public var input: TrajectoryInput
    // Seconds from the video's first frame, to the millisecond: when it went to the machine and when it was done.
    public var start: Double
    public var end: Double
    // `start` on the Mac's clock, RFC 3339 in UTC with milliseconds, as the trail's times.
    public var time: String

    public init(seq: UInt64?, input: TrajectoryInput, start: Double, end: Double, time: String) {
        self.seq = seq
        self.input = input
        self.start = start
        self.end = end
        self.time = time
    }

    public var line: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self) + Data([0x0A])
        }
    }
}

// A video's inputs, timed by the clock that times its frames, so that each lines up with the frames around it.
public enum VideoTimeline {
    // Inputs a video keeps; the rest are counted.
    public static let maximumInputs = 100_000

    public struct Mark: Hashable, Sendable {
        public var input: TrajectoryInput
        public var seq: UInt64?
        // Since the video began.
        public var start: Duration
        public var end: Duration

        public init(input: TrajectoryInput, seq: UInt64?, start: Duration, end: Duration) {
            self.input = input
            self.seq = seq
            self.start = start
            self.end = end
        }
    }

    // Time 0 is the first frame; without a frame there is no movie and no timeline.
    public static func timed(_ marks: [Mark], first: Duration?, began: Date) -> [TimedInput] {
        guard let first else { return [] }
        return marks.map { mark in
            TimedInput(
                seq: mark.seq, input: mark.input, start: seconds(mark.start - first), end: seconds(mark.end - first),
                time: AuditRecord.time(began.addingTimeInterval(seconds(mark.start))))
        }
    }

    // When the first frame was taken, as the trail writes times.
    public static func firstFrame(began: Date, first: Duration?) -> String? {
        first.map { AuditRecord.time(began.addingTimeInterval(seconds($0))) }
    }

    public static func seconds(_ duration: Duration) -> Double {
        (duration / .milliseconds(1)).rounded() / 1000
    }
}

// OSWorld's task config, whose `snapshot` is `machine` here (ADR-0203).
public struct TrajectoryTask: Codable, Hashable, Sendable {
    public static let maximumInstruction = 64 << 10

    public var id: String
    public var instruction: String
    // The machine or template each clone was made from.
    public var machine: String?

    public init(id: String, instruction: String, machine: String? = nil) {
        self.id = id
        self.instruction = instruction
        self.machine = machine
    }

    // 1 to 128 letters, digits, `.`, `_` and `-`, so that it names a folder too.
    public static func isID(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
            }
            && text.first != "."
    }
}

public enum TrajectoryVerdict: String, Codable, Hashable, Sendable, CaseIterable {
    case passed, failed, error, cancelled
}

// The score is OSWorld's result.txt: 1 passed, 0 failed, none when the run never got that far.
public struct TrajectoryOutcome: Codable, Hashable, Sendable {
    public enum Judge: String, Codable, Hashable, Sendable, CaseIterable {
        case check, agent
    }

    public var result: TrajectoryVerdict
    public var score: Double?
    public var judge: Judge?
    public var exitCode: Int32?
    public var signal: Int32?
    public var timedOut: Bool?
    // Why there is no score.
    public var detail: String?

    public init(
        result: TrajectoryVerdict, judge: Judge? = nil, exitCode: Int32? = nil, signal: Int32? = nil,
        timedOut: Bool = false, detail: String? = nil
    ) {
        self.result = result
        score =
            switch result {
            case .passed: 1
            case .failed: 0
            case .error, .cancelled: nil
            }
        self.judge = judge
        self.exitCode = exitCode
        self.signal = signal
        self.timedOut = timedOut ? true : nil
        self.detail = detail
    }

    // Passed only for an exit of 0.
    public static func judged(
        by judge: Judge, exitCode: Int32?, signal: Int32? = nil, timedOut: Bool = false
    ) -> TrajectoryOutcome {
        let passed = exitCode == 0 && signal == nil && !timedOut
        return TrajectoryOutcome(
            result: passed ? .passed : .failed, judge: judge, exitCode: exitCode, signal: signal, timedOut: timedOut)
    }
}

// The agent's program on the Mac, as the run started it and saw it end.
public struct TrajectoryAgentRun: Codable, Hashable, Sendable {
    public var command: [String]
    public var exitCode: Int32?
    public var signal: Int32?
    public var timedOut: Bool
    public var elapsed: Milliseconds
    // Its standard output and error, in the entry.
    public var output: String
    public var errors: String

    public init(
        command: [String], exitCode: Int32?, signal: Int32? = nil, timedOut: Bool = false,
        elapsed: Milliseconds = .milliseconds(0), output: String = TrajectoryPaths.agentOutput,
        errors: String = TrajectoryPaths.agentErrors
    ) {
        self.command = command
        self.exitCode = exitCode
        self.signal = signal
        self.timedOut = timedOut
        self.elapsed = elapsed
        self.output = output
        self.errors = errors
    }
}

public struct TrajectoryEntryFile: Codable, Hashable, Sendable {
    // Relative to the entry's folder.
    public var path: String
    public var bytes: UInt64
    public var sha256: String

    public init(path: String, bytes: UInt64, sha256: String) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }
}

// A video of the entry and where its time 0 is on the Mac's clock, which the events' times are counted from.
public struct TrajectoryEntryVideo: Codable, Hashable, Sendable {
    public var file: String
    public var began: String?
    public var duration: Milliseconds?
    public var frames: Int?
    public var width: Int?
    public var height: Int?

    public init(
        file: String, began: String? = nil, duration: Milliseconds? = nil, frames: Int? = nil, width: Int? = nil,
        height: Int? = nil
    ) {
        self.file = file
        self.began = began
        self.duration = duration
        self.frames = frames
        self.width = width
        self.height = height
    }
}

// `entry.json`: one attempt at a task on one machine (ADR-0203).
public struct TrajectoryEntry: Codable, Hashable, Sendable {
    public static let schemaVersion = "OSMates-trajectory-v1"

    public var schemaVersion: String
    public var id: String
    public var task: TrajectoryTask
    public var outcome: TrajectoryOutcome
    public var trajectory: String
    public var trajectoryVersion: String
    // One input a line, on the timeline of the video each names.
    public var events: String
    public var eventCount: Int
    public var steps: Int
    public var recording: RecordingID?
    public var session: String?
    // The clone as the recording saw it.
    public var machine: RecordedMachine?
    public var videos: [TrajectoryEntryVideo]
    public var agent: TrajectoryAgentRun?
    public var started: String?
    public var ended: String?
    // Every file of the entry but this one, with its size and SHA-256.
    public var files: [TrajectoryEntryFile]
    public var problems: [String]

    public init(
        id: String, task: TrajectoryTask, outcome: TrajectoryOutcome, eventCount: Int = 0, steps: Int = 0,
        recording: RecordingID? = nil, session: String? = nil, machine: RecordedMachine? = nil,
        videos: [TrajectoryEntryVideo] = [], agent: TrajectoryAgentRun? = nil, started: String? = nil,
        ended: String? = nil, files: [TrajectoryEntryFile] = [], problems: [String] = []
    ) {
        schemaVersion = Self.schemaVersion
        self.id = id
        self.task = task
        self.outcome = outcome
        trajectory = TrajectoryPaths.trajectory
        trajectoryVersion = TrajectoryDocument.schemaVersion
        events = TrajectoryPaths.events
        self.eventCount = eventCount
        self.steps = steps
        self.recording = recording
        self.session = session
        self.machine = machine
        self.videos = videos
        self.agent = agent
        self.started = started
        self.ended = ended
        self.files = files
        self.problems = problems
    }

    public var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            return try encoder.encode(self) + Data([0x0A])
        }
    }

    public static func parse(_ data: Data) throws -> TrajectoryEntry {
        let entry = try JSONDecoder().decode(TrajectoryEntry.self, from: data)
        guard entry.schemaVersion == schemaVersion else {
            throw TrajectoryFormatError.version(entry.schemaVersion)
        }
        for file in entry.files where !TrajectoryPaths.isEntryFile(file.path) || file.path == TrajectoryPaths.entry {
            throw TrajectoryFormatError.path(file.path)
        }
        return entry
    }
}

// `events.jsonl`: an input a line, in the order it went to the machine (ADR-0203).
public struct TrajectoryEvent: Codable, Hashable, Sendable {
    // Seconds on `video`'s timeline when the input went to the machine and when it was done.
    public var start: Double
    public var end: Double
    public var time: String
    public var video: String
    // The ATIF step it belongs to, and the trail's record of its request.
    public var step: Int?
    public var seq: UInt64?
    public var input: TrajectoryInput

    public init(
        start: Double, end: Double, time: String, video: String, step: Int?, seq: UInt64?, input: TrajectoryInput
    ) {
        self.start = start
        self.end = end
        self.time = time
        self.video = video
        self.step = step
        self.seq = seq
        self.input = input
    }

    public var line: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self) + Data([0x0A])
        }
    }
}

public enum TrajectoryFormatError: Error, Hashable, Sendable, CustomStringConvertible {
    case version(String)
    case path(String)

    public var description: String {
        switch self {
        case .version(let version):
            "\(version.debugDescription) is not \(TrajectoryEntry.schemaVersion), the entry format this build reads."
        case .path(let path):
            "\(path.debugDescription) is not a relative path inside the entry."
        }
    }
}

// An entry's folder (ADR-0203).
public enum TrajectoryPaths {
    public static let entry = "entry.json"
    public static let trajectory = "trajectory.json"
    public static let events = "events.jsonl"
    public static let agentOutput = "agent/stdout.txt"
    public static let agentErrors = "agent/stderr.txt"
    // A run's own summary, beside its entries.
    public static let run = "run.json"
    public static let manifest = "manifest.json"
    public static let checksums = "SHA256SUMS"

    // A path that stays inside its folder: relative, without `.`, `..`, an empty part or a backslash.
    public static func isEntryFile(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), path.utf8.count <= 1024,
            !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }
}

// The task goes in as a user step after the opening, where ATIF puts a person's instruction.
public enum TrajectoryEntryBuilder {
    public static func build(
        _ document: TrajectoryDocument, task: TrajectoryTask, inputs: [(video: String, inputs: [TimedInput])]
    ) -> (document: TrajectoryDocument, events: [TrajectoryEvent]) {
        var document = document
        var steps = document.steps
        let at = min(1, steps.count)
        steps.insert(
            TrajectoryStep(
                stepID: 0, timestamp: steps.first?.timestamp, source: .user, message: task.instruction), at: at)
        for index in steps.indices {
            steps[index].stepID = index + 1
        }
        var stepOf: [UInt64: Int] = [:]
        for step in steps where step.source == .agent {
            for request in step.extra?.osmates.requests ?? [] {
                stepOf[request.seq] = step.stepID
            }
        }
        var events: [TrajectoryEvent] = []
        for (video, timed) in inputs {
            for input in timed {
                events.append(
                    TrajectoryEvent(
                        start: input.start, end: input.end, time: input.time, video: video,
                        step: input.seq.flatMap { stepOf[$0] }, seq: input.seq, input: input.input))
            }
        }
        // Times on one clock: the Mac's, to the millisecond, then each video's own order.
        let parsed = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let order = events.map { (try? parsed.parse($0.time)) ?? .distantFuture }
        events = zip(events, order).enumerated()
            .sorted { ($0.element.1, $0.element.0.start, $0.offset) < ($1.element.1, $1.element.0.start, $1.offset) }
            .map(\.element.0)
        var lines: [Int: [TrajectoryLines]] = [:]
        for (number, event) in events.enumerated() {
            guard let step = event.step else { continue }
            lines[step, default: []].append(TrajectoryLines(first: number + 1, last: number + 1))
        }
        for index in steps.indices {
            guard let ranges = lines[steps[index].stepID] else { continue }
            var extra = steps[index].extra ?? TrajectoryExtra(TrajectoryStepExtra())
            extra.osmates.events = TrajectoryLines.merged(ranges)
            steps[index].extra = extra
        }
        document.steps = steps
        // events.jsonl replaces the recording's inputs files, which the entry doesn't copy.
        document.extra?.osmates.inputs = nil
        return (document, events)
    }
}

// An export's `manifest.json`, with `SHA256SUMS` beside it (ADR-0203).
public struct TrajectoryManifest: Codable, Hashable, Sendable {
    public static let schemaVersion = "OSMates-trajectory-set-v1"

    public struct Entry: Codable, Hashable, Sendable {
        public var path: String
        public var id: String
        public var task: TrajectoryTask
        public var outcome: TrajectoryOutcome
        public var steps: Int
        public var eventCount: Int
        public var files: Int
        public var bytes: UInt64
        // Of its entry.json.
        public var sha256: String

        public init(
            path: String, id: String, task: TrajectoryTask, outcome: TrajectoryOutcome, steps: Int, eventCount: Int,
            files: Int, bytes: UInt64, sha256: String
        ) {
            self.path = path
            self.id = id
            self.task = task
            self.outcome = outcome
            self.steps = steps
            self.eventCount = eventCount
            self.files = files
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    public var schemaVersion: String
    public var created: String
    public var entries: [Entry]
    public var files: Int
    public var bytes: UInt64
    public var checksums: String

    public init(created: Date, entries: [Entry]) {
        schemaVersion = Self.schemaVersion
        self.created = AuditRecord.time(created)
        self.entries = entries
        files = entries.reduce(0) { $0 + $1.files + 1 }
        bytes = entries.reduce(UInt64(0)) { $0 + $1.bytes }
        checksums = TrajectoryPaths.checksums
    }

    public var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            return try encoder.encode(self) + Data([0x0A])
        }
    }
}

// The GNU and BSD form `sha256sum -c` and `shasum -a 256 -c` read: a digest, two spaces and the path, a line each.
public enum TrajectoryChecksums {
    public static func text(_ files: [(path: String, sha256: String)]) -> String {
        files.sorted { $0.path < $1.path }.map { "\($0.sha256)  \($0.path)\n" }.joined()
    }

    public static func parse(_ text: String) -> [(path: String, sha256: String)] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0].isASCIIHex(count: 64, allowingUppercase: false), parts[1].hasPrefix(" ")
            else { return nil }
            return (String(parts[1].dropFirst()), String(parts[0]))
        }
    }
}

// What the person asks of `osmates trajectory run`.
public struct TrajectoryRunRequest: Hashable, Sendable {
    public static let counts = 1...64
    public static let defaultTimeout = Duration.seconds(30 * 60)
    public static let checkTimeout = Duration.seconds(10 * 60)

    // A machine or template.
    public var source: String
    public var task: TrajectoryTask
    public var count: Int
    // The agent's program on the Mac and its arguments, run in `workingDirectory`, as the person's shell would.
    public var agent: [String]
    public var workingDirectory: String
    // A script on the Mac, run in each clone after the agent, whose exit gives the outcome.
    public var check: String?
    public var parallel: Int?
    // An absolute path on the Mac, a new or empty folder.
    public var folder: String
    public var timeout: Duration

    public init(
        source: String, task: TrajectoryTask, count: Int, agent: [String], workingDirectory: String,
        check: String? = nil, parallel: Int? = nil, folder: String, timeout: Duration = defaultTimeout
    ) {
        self.source = source
        self.task = task
        self.count = count
        self.agent = agent
        self.workingDirectory = workingDirectory
        self.check = check
        self.parallel = parallel
        self.folder = folder
        self.timeout = timeout
    }

    // The variables the agent's program gets beside the Mac's, which say where to act and what to do.
    public func environment(clone: String, index: Int, entry: String) -> [String: String] {
        [
            "OSMATES_MACHINE": clone, "OSMATES_TASK": task.instruction, "OSMATES_TASK_ID": task.id,
            "OSMATES_TRAJECTORY_INDEX": String(index), "OSMATES_TRAJECTORY_FOLDER": entry,
        ]
    }
}

// A clone usually records one session, so the first gets the clone's own folder.
public struct TrajectoryNames: Hashable, Sendable {
    public var prefix: String

    public init(prefix: String = "traj-" + UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(8)) {
        self.prefix = prefix
    }

    public func clone(_ index: Int) -> String { "\(prefix)-\(index)" }

    public func entry(of clone: String, session number: Int) -> String {
        number <= 1 ? clone : "\(clone)-\(number)"
    }
}

// One clone of a run, as `osmates trajectory run --json` prints it.
public struct TrajectoryCloneResult: Codable, Hashable, Sendable {
    public var index: Int
    public var clone: String
    public var outcome: TrajectoryOutcome
    // The entries' folders, one a recorded session.
    public var entries: [String]
    public var agent: TrajectoryAgentRun?
    public var check: GuestProcessState?
    public var deleted: Bool
    // Why the clone stopped short of its entry.
    public var failure: ServiceFailure?
    public var problems: [String]
    public var elapsed: Milliseconds

    public init(
        index: Int, clone: String, outcome: TrajectoryOutcome, entries: [String] = [], agent: TrajectoryAgentRun? = nil,
        check: GuestProcessState? = nil, deleted: Bool = false, failure: ServiceFailure? = nil,
        problems: [String] = [], elapsed: Milliseconds = .milliseconds(0)
    ) {
        self.index = index
        self.clone = clone
        self.outcome = outcome
        self.entries = entries
        self.agent = agent
        self.check = check
        self.deleted = deleted
        self.failure = failure
        self.problems = problems
        self.elapsed = elapsed
    }

    // An entry was written and the clone is gone, whatever the task's outcome.
    public var isCollected: Bool {
        deleted && failure == nil && !entries.isEmpty
    }
}

// What `osmates trajectory run --json` prints, which the run's folder keeps as run.json.
public struct TrajectoryRunResult: Codable, Hashable, Sendable {
    public var task: TrajectoryTask
    public var source: String
    public var folder: String
    public var started: Date
    public var elapsed: Milliseconds
    // How many clones ran at once at most.
    public var concurrent: Int
    public var clones: [TrajectoryCloneResult]
    public var passed: Int
    public var failed: Int
    public var collected: Int

    public init(
        task: TrajectoryTask, source: String, folder: String, started: Date, elapsed: Milliseconds, concurrent: Int,
        clones: [TrajectoryCloneResult]
    ) {
        self.task = task
        self.source = source
        self.folder = folder
        self.started = started
        self.elapsed = elapsed
        self.concurrent = concurrent
        self.clones = clones
        passed = clones.count { $0.outcome.result == .passed }
        failed = clones.count { $0.outcome.result == .failed }
        collected = clones.count(where: \.isCollected)
    }
}

// What `osmates trajectory export --json` prints.
public struct TrajectoryExportResult: Codable, Hashable, Sendable {
    public var folder: String
    public var manifest: String
    public var checksums: String
    public var entries: Int
    public var files: Int
    public var bytes: UInt64
    public var skipped: [TrajectorySkippedEntry]

    public init(
        folder: String, entries: Int, files: Int, bytes: UInt64, skipped: [TrajectorySkippedEntry]
    ) {
        self.folder = folder
        manifest = folder + "/" + TrajectoryPaths.manifest
        checksums = folder + "/" + TrajectoryPaths.checksums
        self.entries = entries
        self.files = files
        self.bytes = bytes
        self.skipped = skipped
    }
}

public struct TrajectorySkippedEntry: Codable, Hashable, Sendable {
    public var path: String
    public var problem: String

    public init(path: String, problem: String) {
        self.path = path
        self.problem = problem
    }
}
