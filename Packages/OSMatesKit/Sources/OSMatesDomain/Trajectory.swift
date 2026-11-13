import Foundation

// ATIF pinned to v1.6, the first with images as files and before v1.7 changed its references (ADR-0101 point 15).
public struct TrajectoryDocument: Codable, Hashable, Sendable {
    public static let schemaVersion = "ATIF-v1.6"

    public var schemaVersion: String
    public var sessionID: String
    public var agent: TrajectoryAgent
    public var steps: [TrajectoryStep]
    public var extra: TrajectoryExtra<TrajectoryRecordingExtra>?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case agent, steps, extra
    }

    public init(
        sessionID: String, agent: TrajectoryAgent, steps: [TrajectoryStep],
        extra: TrajectoryExtra<TrajectoryRecordingExtra>? = nil
    ) {
        schemaVersion = Self.schemaVersion
        self.sessionID = sessionID
        self.agent = agent
        self.steps = steps
        self.extra = extra
    }

    public var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            return try encoder.encode(self) + Data([0x0A])
        }
    }
}

// What OSMates adds under a value's `extra`.
public struct TrajectoryExtra<Value: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public var osmates: Value

    public init(_ osmates: Value) {
        self.osmates = osmates
    }
}

public struct TrajectoryAgent: Codable, Hashable, Sendable {
    public var name: String
    public var version: String
    public var extra: TrajectoryExtra<TrajectoryClient>?

    public init(name: String, version: String, extra: TrajectoryExtra<TrajectoryClient>? = nil) {
        self.name = name
        self.version = version
        self.extra = extra
    }
}

// The agent's client as osmatesd named it from its signature, and the name it reported.
public struct TrajectoryClient: Codable, Hashable, Sendable {
    public var kind: String?
    public var organization: String?
    public var signer: String?
    public var reportedName: String?

    public init(kind: String? = nil, organization: String? = nil, signer: String? = nil, reportedName: String? = nil) {
        self.kind = kind
        self.organization = organization
        self.signer = signer
        self.reportedName = reportedName
    }
}

public struct TrajectoryStep: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Hashable, Sendable, CaseIterable {
        case system, user, agent
    }

    public var stepID: Int
    public var timestamp: String?
    public var source: Source
    public var message: String
    public var toolCalls: [TrajectoryToolCall]?
    public var observation: TrajectoryObservation?
    public var extra: TrajectoryExtra<TrajectoryStepExtra>?

    enum CodingKeys: String, CodingKey {
        case stepID = "step_id"
        case toolCalls = "tool_calls"
        case timestamp, source, message, observation, extra
    }

    public init(
        stepID: Int, timestamp: String?, source: Source, message: String, toolCalls: [TrajectoryToolCall]? = nil,
        observation: TrajectoryObservation? = nil, extra: TrajectoryExtra<TrajectoryStepExtra>? = nil
    ) {
        self.stepID = stepID
        self.timestamp = timestamp
        self.source = source
        self.message = message
        self.toolCalls = toolCalls
        self.observation = observation
        self.extra = extra
    }
}

// Arguments stay `{}`: what reached the machine is not what the client sent; the trail's detail is in `extra`.
public struct TrajectoryToolCall: Codable, Hashable, Sendable {
    public var toolCallID: String
    public var functionName: String
    public var arguments: [String: AuditValue]

    enum CodingKeys: String, CodingKey {
        case toolCallID = "tool_call_id"
        case functionName = "function_name"
        case arguments
    }

    public init(toolCallID: String, functionName: String) {
        self.toolCallID = toolCallID
        self.functionName = functionName
        arguments = [:]
    }
}

public struct TrajectoryObservation: Codable, Hashable, Sendable {
    public var results: [TrajectoryResult]

    public init(results: [TrajectoryResult]) {
        self.results = results
    }
}

public struct TrajectoryResult: Codable, Hashable, Sendable {
    public var sourceCallID: String?
    public var content: [TrajectoryContent]

    enum CodingKeys: String, CodingKey {
        case sourceCallID = "source_call_id"
        case content
    }

    public init(sourceCallID: String?, content: [TrajectoryContent]) {
        self.sourceCallID = sourceCallID
        self.content = content
    }
}

public struct TrajectoryContent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case text, image
    }

    public var type: Kind
    public var text: String?
    public var source: TrajectoryImage?

    public static func text(_ text: String) -> TrajectoryContent {
        TrajectoryContent(type: .text, text: text, source: nil)
    }

    public static func image(_ path: String) -> TrajectoryContent {
        TrajectoryContent(type: .image, text: nil, source: TrajectoryImage(mediaType: "image/png", path: path))
    }
}

public struct TrajectoryImage: Codable, Hashable, Sendable {
    public var mediaType: String
    public var path: String

    enum CodingKeys: String, CodingKey {
        case mediaType = "media_type"
        case path
    }
}

// A request of a step as the trail recorded it.
public struct TrajectoryRequest: Codable, Hashable, Sendable {
    public var op: String
    public var seq: UInt64
    public var detail: [String: AuditValue]
    public var outcome: AuditOutcome?

    public init(op: String, seq: UInt64, detail: [String: AuditValue], outcome: AuditOutcome?) {
        self.op = op
        self.seq = seq
        self.detail = detail
        self.outcome = outcome
    }
}

public struct TrajectoryStepExtra: Codable, Hashable, Sendable {
    public var requests: [TrajectoryRequest]?
    public var pointer: [RecordedPointer]?
    public var morePointer: Int?
    public var frames: [FrameID]?
    public var trees: [String]?
    public var casts: [String]?
    // The lines of `egress.jsonl` copied at the end of its requests (ADR-0101 point 17).
    public var egress: [TrajectoryLines]?
    // A trajectory entry's lines of `events.jsonl`, the inputs its requests sent (ADR-0203).
    public var events: [TrajectoryLines]?
    // The step's image is the newest screen before it: the step changed nothing OSMates saw.
    public var unchanged: Bool?
    // A system step's event from the trail.
    public var event: String?
    public var seq: UInt64?
    public var detail: [String: AuditValue]?
    // Step 1's machine and recording.
    public var machine: RecordedMachine?
    public var recording: RecordingID?

    public init() {}
}

public struct TrajectoryRecordingExtra: Codable, Hashable, Sendable {
    public var recording: RecordingID
    public var machine: RecordedMachine?
    public var firstSeq: UInt64?
    public var lastSeq: UInt64?
    public var casts: [String]
    public var trees: [String]
    // The display's videos that left a file (ADR-0101 point 13).
    public var videos: [String]?
    // A trajectory recording's inputs, a file a video (ADR-0203).
    public var inputs: [String]?
    // The machine's egress log while the recording was open (point 17).
    public var egress: TrajectoryEgress?
    public var problems: [String]
}

// What the machine's egress log kept of its network, as its network access when the recording opened says, and the
// file of the lines copied; no file when none was. The lines hold the guest's names, so the document quotes none.
public struct TrajectoryEgress: Codable, Hashable, Sendable {
    public var logging: EgressLogging?
    public var file: String?
    public var lines: Int

    public init(logging: EgressLogging?, file: String?, lines: Int) {
        self.logging = logging
        self.file = file
        self.lines = lines
    }
}

// Lines of a file by their numbers from 1, both included.
public struct TrajectoryLines: Codable, Hashable, Sendable {
    public var first: Int
    public var last: Int

    public init(first: Int, last: Int) {
        self.first = first
        self.last = last
    }

    // Adjacent or overlapping ranges as one, in order.
    public static func merged(_ ranges: [TrajectoryLines]) -> [TrajectoryLines] {
        var merged: [TrajectoryLines] = []
        for range in ranges.sorted(by: { ($0.first, $0.last) < ($1.first, $1.last) }) {
            if let last = merged.last, range.first <= last.last + 1 {
                merged[merged.count - 1].last = max(last.last, range.last)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}

// One agent step per MCP tool call of the recording's session, from the trail, with its screens from the index.
public enum TrajectoryBuilder {
    private static let events: Set<String> = [
        "controlStarted", "controlPaused", "personTookControl", "controlResumed", "controlEnded", "state", "deleted",
    ]

    private struct Call {
        var key: String
        var records: [AuditRecord]
        var seqs: Set<UInt64> { Set(records.map(\.seq)) }
        var first: AuditRecord { records[0] }
    }

    private enum Item {
        case call(Call)
        case event(AuditRecord)

        var seq: UInt64 {
            switch self {
            case .call(let call): call.first.seq
            case .event(let record): record.seq
            }
        }
    }

    // `path` names an index file, such as `screens/<sha256>.png`, as the document shows it.
    public static func build(
        _ id: RecordingID, records: [AuditRecord], index: [RecordingIndexLine], path: (String) -> String
    ) -> (document: TrajectoryDocument, problems: [String]) {
        var problems: [String] = []
        let open = index.first { $0.type == .open }
        if open == nil {
            problems.append("The recording's index has no open line.")
        }
        let session = open?.by?.session ?? ""
        let records = records.sorted { $0.seq < $1.seq }
        var results: [UInt64: AuditRecord] = [:]
        var jobs: [UInt64: AuditRecord] = [:]
        for record in records {
            guard let ref = record.ref else { continue }
            if record.type == .result {
                results[ref] = results[ref] ?? record
            } else if record.type == .job {
                jobs[ref] = jobs[ref] ?? record
            }
        }
        var calls: [Call] = []
        var positions: [String: Int] = [:]
        for record in records
        where record.type == .call && record.by?.kind == .agent && record.by?.session == session {
            let key = record.tool?.call ?? "seq-\(record.seq)"
            if let position = positions[key] {
                calls[position].records.append(record)
            } else {
                positions[key] = calls.count
                calls.append(Call(key: key, records: [record]))
            }
        }
        let events = records.filter { $0.type == .event && Self.events.contains($0.op ?? "") }
        let screens = index.filter { $0.type == .screen }
        let attached = attach(screens.filter { $0.cause == .lease || $0.cause == .resumed }, to: events)

        let videos = RecordingFiles.videos(in: index).map { path($0.file) }
        let inputs = RecordingFiles.inputs(in: index).map { path($0.file) }
        let egress = egress(of: index, machine: open?.machine, path: path)
        var steps = [opening(open, id: id, session: session, hasVideo: !videos.isEmpty, egress: egress)]
        let items = (calls.map(Item.call) + events.map(Item.event)).sorted { $0.seq < $1.seq }
        for item in items {
            let id = steps.count + 1
            switch item {
            case .call(let call):
                for record in call.records where results[record.seq] == nil {
                    problems.append(
                        "Call \(record.seq) (\(record.tool.map { "\($0.name) #\($0.call)" } ?? record.op ?? "")) has "
                            + "no result in the trail.")
                }
                steps.append(
                    step(
                        id, call, results: results, jobs: jobs, index: index, screens: screens, path: path))
            case .event(let record):
                steps.append(
                    system(
                        id, record, machine: open?.machine, own: attached[record.seq] ?? [], screens: screens,
                        path: path))
            }
        }
        let casts = index.filter { $0.type == .cast }.compactMap(\.file).map(path)
        let trees = index.filter { $0.type == .tree }.compactMap(\.file).map(path)
        let actor = open?.by
        let detail = records.first { $0.type == .session && $0.op == "open" && $0.by?.session == session }?.detail
        let client = TrajectoryClient(
            kind: actor?.clientKind, organization: actor?.organization, signer: detail?["signer"]?.string,
            reportedName: detail?["reportedName"]?.string)
        let document = TrajectoryDocument(
            sessionID: session,
            agent: TrajectoryAgent(
                name: actor?.client ?? "unknown", version: "unknown", extra: TrajectoryExtra(client)),
            steps: steps,
            extra: TrajectoryExtra(
                TrajectoryRecordingExtra(
                    recording: id, machine: open?.machine, firstSeq: records.first?.seq,
                    lastSeq: records.last?.seq, casts: casts, trees: trees, videos: videos.isEmpty ? nil : videos,
                    inputs: inputs.isEmpty ? nil : inputs, egress: egress, problems: problems)))
        return (document, problems)
    }

    // Nil for a recording that neither names the machine's network access nor copied a line.
    private static func egress(of index: [RecordingIndexLine], machine: RecordedMachine?, path: (String) -> String)
        -> TrajectoryEgress?
    {
        let lines = index.filter { $0.type == .egress }.compactMap(\.lines).reduce(0, +)
        let file = RecordingFiles.egressLog(in: index).map { path($0.file) }
        guard machine?.egress != nil || file != nil else { return nil }
        return TrajectoryEgress(logging: machine?.egressLogging, file: file, lines: lines)
    }

    // The ranges of `egress.jsonl` its requests' copies wrote.
    private static func egressLines(of seqs: Set<UInt64>, in index: [RecordingIndexLine]) -> [TrajectoryLines] {
        let ranges = index.compactMap { line -> TrajectoryLines? in
            guard line.type == .egress, line.seq.map(seqs.contains) == true, let first = line.first,
                let count = line.lines, count > 0
            else { return nil }
            return TrajectoryLines(first: first, last: first + count - 1)
        }
        return TrajectoryLines.merged(ranges)
    }

    // Each lease screen goes to the newest start of a lease at or before it, each resumed screen to the newest resume.
    private static func attach(_ screens: [RecordingIndexLine], to events: [AuditRecord]) -> [UInt64:
        [RecordingIndexLine]]
    {
        var attached: [UInt64: [RecordingIndexLine]] = [:]
        for screen in screens {
            let op = screen.cause == .lease ? "controlStarted" : "controlResumed"
            let matching = events.filter { $0.op == op }
            guard !matching.isEmpty else { continue }
            let date = screen.date ?? .distantFuture
            let event = matching.last { ($0.date ?? .distantPast) <= date } ?? matching[0]
            attached[event.seq, default: []].append(screen)
        }
        return attached
    }

    // The setting may have changed since the open line, so the index's videos tell whether there is one.
    private static func opening(
        _ open: RecordingIndexLine?, id: RecordingID, session: String, hasVideo: Bool, egress: TrajectoryEgress?
    ) -> TrajectoryStep {
        var extra = TrajectoryStepExtra()
        extra.machine = open?.machine
        extra.recording = id
        guard let open, let machine = open.machine else {
            return TrajectoryStep(
                stepID: 1, timestamp: nil, source: .system, message: "OSMates recording \(id)",
                extra: TrajectoryExtra(extra))
        }
        let display = machine.width.flatMap { width in machine.height.map { " with a \(width) x \($0) display" } } ?? ""
        let video = hasVideo ? ", and a video of the display while it held the machine" : ""
        let message =
            "OSMates recorded \(open.by?.client ?? "an agent")'s session \(session) on \(machine.name) "
            + "(\(machine.system.rawValue) on \(machine.engine.rawValue)\(display)): the screens it got and OSMates "
            + "took while it held the machine, the trees it read and its programs' output\(video)."
            + network(egress, machine: machine.name)
        return TrajectoryStep(
            stepID: 1, timestamp: open.time, source: .system, message: message, extra: TrajectoryExtra(extra))
    }

    // What the machine's egress log holds, in sentences after the opening's.
    private static func network(_ egress: TrajectoryEgress?, machine: String) -> String {
        guard let egress else { return "" }
        var sentences: [String] = []
        switch egress.logging {
        case .unseen?:
            sentences.append("OSMates saw none of \(machine)'s network: Virtualization.framework carried it.")
        case .partial?:
            sentences.append(
                "\(machine)'s network was open, so its egress log keeps only refusals to the Mac's loopback and the "
                    + "credential proxy's requests.")
        case .traffic?, nil:
            break
        }
        if let file = egress.file {
            let lines = egress.lines == 1 ? "1 line" : "\(egress.lines) lines"
            sentences.append("\(lines) of \(machine)'s egress log \(egress.lines == 1 ? "is" : "are") in \(file).")
        } else if egress.logging != .unseen {
            sentences.append("\(machine)'s egress log got no line.")
        }
        return sentences.map { " " + $0 }.joined()
    }

    private static func step(
        _ id: Int, _ call: Call, results: [UInt64: AuditRecord], jobs: [UInt64: AuditRecord],
        index: [RecordingIndexLine], screens: [RecordingIndexLine], path: (String) -> String
    ) -> TrajectoryStep {
        let seqs = call.seqs
        let first = call.first
        let last = call.records.last ?? first
        let own = screens.filter { screen in
            (screen.cause == .agent || screen.cause == .after)
                && (screen.seq.map(seqs.contains) == true || screen.after.map(seqs.contains) == true)
        }
        var images = own
        var unchanged: Bool?
        if images.isEmpty {
            let end = results[last.seq]?.date ?? last.date ?? .distantFuture
            let newest = screens.last { screen in
                if let seq = screen.seq { return seq <= last.seq }
                return (screen.date ?? .distantFuture) <= end
            }
            if let newest {
                images = [newest]
                unchanged = true
            }
        }
        var extra = TrajectoryStepExtra()
        extra.requests = call.records.map { record in
            TrajectoryRequest(
                op: record.op ?? "", seq: record.seq, detail: record.detail, outcome: results[record.seq]?.outcome)
        }
        let inputs = index.filter { $0.type == .input && $0.seq.map(seqs.contains) == true }
        let pointer = inputs.flatMap { $0.pointer ?? [] }
        extra.pointer = pointer.isEmpty ? nil : pointer
        let more = inputs.compactMap(\.more).reduce(0, +)
        extra.morePointer = more > 0 ? more : nil
        let frames = own.compactMap(\.frame)
        extra.frames = frames.isEmpty ? nil : frames
        let trees = index.filter { $0.type == .tree && $0.seq.map(seqs.contains) == true }.compactMap(\.file)
        extra.trees = trees.isEmpty ? nil : trees.map(path)
        let casts = index.filter { $0.type == .cast && $0.seq.map(seqs.contains) == true }.compactMap(\.file)
        extra.casts = casts.isEmpty ? nil : casts.map(path)
        let egress = egressLines(of: seqs, in: index)
        extra.egress = egress.isEmpty ? nil : egress
        extra.unchanged = unchanged
        let callID = first.tool?.call ?? call.key
        var content = [TrajectoryContent.text(outcome(of: call, results: results, jobs: jobs))]
        content += images.compactMap(\.file).map { .image(path($0)) }
        return TrajectoryStep(
            stepID: id, timestamp: first.time, source: .agent, message: "",
            toolCalls: [TrajectoryToolCall(toolCallID: callID, functionName: first.tool?.name ?? first.op ?? "")],
            observation: TrajectoryObservation(results: [TrajectoryResult(sourceCallID: callID, content: content)]),
            extra: TrajectoryExtra(extra))
    }

    // The first request's outcome, with a program's end when the call started one.
    private static func outcome(of call: Call, results: [UInt64: AuditRecord], jobs: [UInt64: AuditRecord]) -> String {
        var text = results[call.first.seq]?.outcome.map(describe) ?? "no result"
        for record in call.records {
            guard let job = jobs[record.seq] else { continue }
            var parts = [job.outcome.map(describe) ?? "ended"]
            if let code = job.detail["exitCode"]?.integer {
                parts.append("exit \(code)")
            }
            if let signal = job.detail["signal"]?.integer {
                parts.append("signal \(signal)")
            }
            if job.detail["timedOut"]?.bool == true {
                parts.append("timed out")
            }
            let bytes = GuestOutputStream.allCases.compactMap { job.detail[$0.rawValue + "Bytes"]?.integer }
            if !bytes.isEmpty {
                parts.append("\(bytes.reduce(0, +)) bytes of output")
            }
            text += "; job \(job.job?.description ?? ""): " + parts.joined(separator: ", ")
        }
        return text
    }

    // A failure's text may quote the guest, so it is marked as the agent saw it (ADR-0102).
    private static func describe(_ outcome: AuditOutcome) -> String {
        switch outcome.result {
        case .ok: "ok"
        case .refused: "refused: " + [outcome.operation, outcome.reason].compactMap(\.self).joined(separator: ", ")
        case .asked: "asked"
        case .failed: "failed: " + (outcome.error.map(GuestMarkup.inline) ?? "error")
        case .cancelled: "cancelled"
        }
    }

    // A lease's start or the person's resume without a screen of its own, as on an unchanged frame, shows the newest
    // screen before it, marked unchanged, as an agent step does.
    private static func system(
        _ id: Int, _ record: AuditRecord, machine: RecordedMachine?, own: [RecordingIndexLine],
        screens: [RecordingIndexLine], path: (String) -> String
    ) -> TrajectoryStep {
        let name = machine?.name ?? record.machine?.name ?? "the machine"
        let holder = record.detail["holder"]?.string ?? "the agent"
        let message =
            switch record.op ?? "" {
            case "controlStarted": "\(holder) took \(name)."
            case "controlPaused": "The person paused \(holder) and has \(name)."
            case "personTookControl": "The person used \(name)'s window."
            case "controlResumed": "The person gave \(name) back to \(holder)."
            case "controlEnded": "The lease of \(holder) ended: \(record.detail["reason"]?.string ?? "")."
            case "deleted": "\(name) was deleted."
            default: "\(name) is \(record.detail["state"]?.string ?? "changed")."
            }
        var extra = TrajectoryStepExtra()
        extra.event = record.op
        extra.seq = record.seq
        extra.detail = record.detail.isEmpty ? nil : record.detail
        var shown = own
        if shown.isEmpty, ["controlStarted", "controlResumed"].contains(record.op ?? "") {
            let date = record.date ?? .distantPast
            if let newest = screens.last(where: { ($0.date ?? .distantFuture) <= date }) {
                shown = [newest]
                extra.unchanged = true
            }
        }
        let images = shown.compactMap(\.file).map { TrajectoryContent.image(path($0)) }
        return TrajectoryStep(
            stepID: id, timestamp: record.time, source: .system, message: message,
            observation: images.isEmpty
                ? nil : TrajectoryObservation(results: [TrajectoryResult(sourceCallID: nil, content: images)]),
            extra: TrajectoryExtra(extra))
    }
}
