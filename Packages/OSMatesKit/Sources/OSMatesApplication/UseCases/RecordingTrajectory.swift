import Foundation
import OSMatesDomain

// Built in the client from pages, so no reply carries a whole recording (ADR-0101 points 14 and 15).
public struct RecordingTrajectory: Sendable {
    public enum Paths: Sendable {
        // The recording's own files, for `recordings show`.
        case absolute
        // `images/`, `trees/`, `casts/` and `video/` beside `trajectory.json`, for an export.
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
        var problems: [String] = []
        var lines: [(number: Int, line: RecordingIndexLine)] = []
        for (index, data) in raw.enumerated() {
            if let line = try? RecordingIndexLine.parse(data) {
                lines.append((index + 1, line))
            } else {
                problems.append("Line \(index + 1) of the index is not a line of a recording.")
            }
        }
        guard let open = lines.first(where: { $0.line.type == .open })?.line, let machine = open.machine else {
            throw ServiceError.invalidInput("Recording \(id) has no open line.")
        }
        let since = (open.date ?? .distantPast).addingTimeInterval(-1)
        let records = try await pages(AuditQuery(machine: machine.id.description, since: since))
        let opened = records.first { $0.op == "recordingOpened" && $0.detail["recording"]?.string == id.description }
        let firstSeq = open.seq ?? opened?.seq ?? 0
        var lastSeq = AuditRecord.maximumSeq
        if let close = lines.last(where: { $0.line.type == .close }), !page.isOpen {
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
            let opening = try await pages(AuditQuery(session: session, seqs: 1...firstSeq)).first(where: {
                $0.type == .session && $0.op == "open"
            })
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
            files: Self.files(of: index), problems: problems, notes: built.problems)
    }

    private func pages(_ query: AuditQuery) async throws -> [AuditRecord] {
        var query = query
        var records: [AuditRecord] = []
        repeat {
            let page = try await audit.auditRecords(query)
            records += page.entries.compactMap { try? AuditLine.parse(Data($0.text.utf8)).get().record }
            query.after = page.next
        } while query.after != nil
        return records
    }

    // Each screen once, each tree, cast and video, with the SHA-256 the index gives it.
    private static func files(of index: [RecordingIndexLine]) -> [RecordingFile] {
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

    public init(
        id: RecordingID, machine: RecordedMachine, isOpen: Bool, document: TrajectoryDocument, folder: URL,
        files: [RecordingFile], problems: [String], notes: [String] = []
    ) {
        self.id = id
        self.machine = machine
        self.isOpen = isOpen
        self.document = document
        self.folder = folder
        self.files = files
        self.problems = problems
        self.notes = notes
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
