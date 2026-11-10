import Foundation
import OSMatesDomain

// Built in the client from pages of the recording's span of the trail, so no reply carries a whole recording
// (ADR-0101 points 14 and 15, ADR-0107 point 11).
public struct RecordingTrajectory: Sendable {
    public enum Paths: Sendable {
        // The recording's own files, for `recordings show`.
        case absolute
        // `images/`, `trees/`, `casts/`, `video/` and `egress.jsonl` beside `trajectory.json`, for an export.
        case relative
    }

    private let recordings: any RecordingService
    private let audit: any AuditService

    public init(recordings: any RecordingService, audit: any AuditService) {
        self.recordings = recordings
        self.audit = audit
    }

    public func build(_ id: RecordingID, paths: Paths) async throws -> RecordingExport {
        var raw: [Data] = []
        var query = RecordingIndexQuery(id: id)
        var page: RecordingIndexPage
        repeat {
            page = try await recordings.recordingIndex(query)
            raw += page.lines
            query.after = page.next ?? query.after
        } while page.next != nil
        let folder = page.folder
        let parsed = Self.lines(of: raw)
        let lines = parsed.lines
        var problems = parsed.problems
        guard let open = lines.first(where: { $0.line.type == .open })?.line, let machine = open.machine else {
            throw ServiceError.invalidInput("Recording \(id) has no open line.")
        }
        let close = page.isOpen ? nil : lines.last(where: { $0.line.type == .close })
        // A minute past the close covers the results and job ends that came after it.
        let until = close?.line.date.map { $0.addingTimeInterval(60) }
        let since = (open.date ?? .distantPast).addingTimeInterval(-1)
        var opened = open.seq
        if opened == nil {
            // A lease opens a recording with no call in flight: its open record comes before every call it holds.
            let below = lines.compactMap(\.line.seq).min()
            opened = try await newest(
                AuditQuery(since: since, seqs: below.map { 1...max($0, 1) }, newestFirst: true),
                where: { $0.op == "recordingOpened" && $0.detail["recording"]?.string == id.description })?.seq
            if opened == nil {
                problems.append("The trail has no record of the recording's open: its span starts a second before it.")
            }
        }
        let records = try await span(
            AuditQuery(
                since: opened == nil ? since : nil, until: until, seqs: (opened ?? 0)...AuditRecord.maximumSeq),
            machine: machine, session: open.by?.session)
        let firstSeq = opened ?? records.first?.seq ?? 0
        var lastSeq = AuditRecord.maximumSeq
        if let close {
            if let record = records.first(where: {
                $0.op == "recordingClosed" && $0.detail["recording"]?.string == id.description
            }) {
                lastSeq = record.seq
                var through = Data()
                for line in raw.prefix(close.number) {
                    through.append(line)
                    through.append(0x0A)
                }
                if record.detail["sha256"]?.string != AuditDigest.sha256Hex(through) {
                    problems.append(
                        "The index differs from the trail: record \(record.seq) holds another SHA-256 of it.")
                }
            } else {
                problems.append("The trail has no record of the recording's close.")
            }
        } else {
            problems.append("The recording is open: the trail has no record of its close to check its index against.")
        }
        let range = firstSeq...lastSeq
        var kept = records.filter { range.contains($0.seq) || $0.ref.map(range.contains) == true }
        if let session = open.by?.session, firstSeq > 0,
            let opening = try await newest(
                AuditQuery(
                    since: AuditActor.sessionStart(session).map { $0.addingTimeInterval(-60) }, seqs: 1...firstSeq,
                    newestFirst: true),
                where: { $0.type == .session && $0.op == "open" && $0.by?.session == session })
        {
            kept.append(opening)
        }
        let index = lines.map(\.line)
        let name: (String) -> String =
            switch paths {
            case .absolute: { folder.appending(path: $0).path(percentEncoded: false) }
            case .relative: RecordingFiles.exported
            }
        let built = TrajectoryBuilder.build(id, records: kept, index: index, path: name)
        var document = built.document
        document.extra?.osmates.problems = problems + built.problems
        return RecordingExport(
            id: id, machine: machine, isOpen: page.isOpen, document: document, folder: folder,
            files: Self.files(of: index), problems: problems, notes: built.problems, index: index)
    }

    // The recording's span of the trail, read once and unfiltered: the machine's records, by its identifier or by its
    // name when a record has none, the session's own records, and what refers to a record kept.
    private func span(_ query: AuditQuery, machine: RecordedMachine, session: String?) async throws -> [AuditRecord] {
        var query = query
        var records: [AuditRecord] = []
        var kept = Set<UInt64>()
        repeat {
            let page = try await audit.auditRecords(query)
            for entry in page.entries {
                guard case .success(let parsed) = AuditLine.parse(Data(entry.text.utf8)) else { continue }
                let record = parsed.record
                let named = record.machine.map { $0.id.map { $0 == machine.id } ?? ($0.name == machine.name) }
                let own = record.type == .session && session != nil && record.by?.session == session
                guard named == true || own || record.ref.map(kept.contains) == true else { continue }
                kept.insert(record.seq)
                records.append(record)
            }
            query.after = page.next
        } while query.after != nil
        return records
    }

    // The newest record of a newest-first walk that `matches`, which ends the walk.
    private func newest(_ query: AuditQuery, where matches: (AuditRecord) -> Bool) async throws -> AuditRecord? {
        var query = query
        repeat {
            let page = try await audit.auditRecords(query)
            for entry in page.entries {
                if case .success(let parsed) = AuditLine.parse(Data(entry.text.utf8)), matches(parsed.record) {
                    return parsed.record
                }
            }
            query.before = page.next
        } while query.before != nil
        return nil
    }

    // The index's lines that parse and name only a file a recording makes, by their number from 1, before the document
    // and the files are made of them.
    static func lines(of raw: [Data]) -> (lines: [(number: Int, line: RecordingIndexLine)], problems: [String]) {
        var lines: [(number: Int, line: RecordingIndexLine)] = []
        var problems: [String] = []
        for (index, data) in raw.enumerated() {
            guard let line = try? RecordingIndexLine.parse(data) else {
                problems.append("Line \(index + 1) of the index is not a line of a recording.")
                continue
            }
            if let file = line.file, !RecordingFiles.isOwn(file) {
                problems.append(
                    "Line \(index + 1) of the index names \(GuestText.escaped(file)), which is not a file of a "
                        + "recording, so it is left out.")
                continue
            }
            lines.append((index + 1, line))
        }
        return (lines, problems)
    }

    // Each screen once, each tree, cast and video, and the egress log, with the SHA-256 the index gives it.
    static func files(of index: [RecordingIndexLine]) -> [RecordingFile] {
        var files: [RecordingFile] = []
        var named = Set<String>()
        let ends = Dictionary(
            index.filter { $0.type == .castEnd }.compactMap { line in line.job.map { ($0, line) } }
        ) { first, _ in first }
        let videos = RecordingFiles.videos(in: index)
        for line in index {
            guard let file = line.file, line.type != .videoEnd, named.insert(file).inserted else { continue }
            let sha256: String?
            switch line.type {
            case .screen, .tree: sha256 = line.sha256
            case .cast: sha256 = line.job.flatMap { ends[$0] }?.sha256
            case .video:
                guard let video = videos.first(where: { $0.file == file }) else { continue }
                sha256 = video.sha256
            case .egress:
                guard let egress = RecordingFiles.egressLog(in: index) else { continue }
                sha256 = egress.sha256
            default: continue
            }
            files.append(RecordingFile(file: file, name: RecordingFiles.exported(file), sha256: sha256))
        }
        return files
    }
}

public struct RecordingExport: Sendable {
    public var id: RecordingID
    public var machine: RecordedMachine
    public var isOpen: Bool
    public var document: TrajectoryDocument
    // The recording's own folder, which `files` are in.
    public var folder: URL
    public var files: [RecordingFile]
    // What breaks the recording's anchor in the trail, or leaves it open.
    public var problems: [String]
    // Calls the trail has no result for, as one in flight when osmatesd exited.
    public var notes: [String]
    // The index's lines that read, which give each file's size and SHA-256.
    public var index: [RecordingIndexLine]

    public init(
        id: RecordingID, machine: RecordedMachine, isOpen: Bool, document: TrajectoryDocument, folder: URL,
        files: [RecordingFile], problems: [String], notes: [String] = [], index: [RecordingIndexLine] = []
    ) {
        self.id = id
        self.machine = machine
        self.isOpen = isOpen
        self.document = document
        self.folder = folder
        self.files = files
        self.problems = problems
        self.notes = notes
        self.index = index
    }
}

public struct RecordingFile: Hashable, Sendable {
    // Its path in the recording's folder, such as `screens/<sha256>.png`.
    public var file: String
    // Its path in an export.
    public var name: String
    // Nil for a cast whose program still runs, or a video still written.
    public var sha256: String?

    public init(file: String, name: String, sha256: String?) {
        self.file = file
        self.name = name
        self.sha256 = sha256
    }
}
