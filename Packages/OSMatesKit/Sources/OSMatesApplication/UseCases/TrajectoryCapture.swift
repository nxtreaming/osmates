import Foundation
import OSMatesDomain

// Reads the recording through the person's requests, as `recordings export` does (ADR-0203).
public struct TrajectoryCapture: TrajectoryEntryWriting {
    static let chunk = 1 << 20
    // An inputs file holds at most `VideoTimeline.maximumInputs` lines of a few hundred bytes, text included.
    static let inputsLimit: UInt64 = 1 << 30

    private let recordings: any RecordingService
    private let audit: any AuditService
    private let files: any HostFileSystem

    public init(recordings: any RecordingService, audit: any AuditService, files: any HostFileSystem) {
        self.recordings = recordings
        self.audit = audit
        self.files = files
    }

    // The person's `trajectory capture`; a run asked for the edition when it planned.
    public func capture(
        _ recording: RecordingID, as draft: TrajectoryEntryDraft, to folder: String, editions: any EditionSource
    ) async throws -> TrajectoryEntry {
        try await editions.require(.trajectories, .add)
        return try await write(recording, as: draft, to: folder)
    }

    // `folder` is new or holds only the draft's own files.
    public func write(_ recording: RecordingID, as draft: TrajectoryEntryDraft, to folder: String) async throws
        -> TrajectoryEntry
    {
        let export = try await RecordingTrajectory(recordings: recordings, audit: audit).build(
            recording, paths: .relative)
        let target = try files.resolve(folder).path
        let own = Set(draft.files.compactMap { $0.split(separator: "/").first.map(String.init) })
        guard try files.contents(of: target).allSatisfy(own.contains) else {
            throw ServiceError.invalidInput("\(folder) is not empty; write an entry into a new folder.")
        }
        var problems = export.problems + export.notes
        let source = try files.resolve(export.folder.path(percentEncoded: false)).path
        let timed = readInputs(of: export, in: source, problems: &problems)
        let built = TrajectoryEntryBuilder.build(export.document, task: draft.task, inputs: timed)
        var written: [TrajectoryEntryFile] = []
        written.append(try await create(target, TrajectoryPaths.trajectory, try built.document.json))
        var events = Data()
        for event in built.events {
            events.append(try event.line)
        }
        written.append(try await create(target, TrajectoryPaths.events, events))
        for file in export.files where !file.file.hasPrefix("inputs-") {
            do {
                let copied = try await copy(source + "/" + file.file, to: target, as: file.name)
                if let expected = file.sha256, copied.sha256 != expected {
                    problems.append(
                        "\(file.name) differs from the recording's index: its SHA-256 is \(copied.sha256), not "
                            + "\(expected).")
                }
                written.append(copied)
            } catch {
                problems.append("\(file.name) could not be copied from the recording: \(error)")
            }
        }
        for name in draft.files {
            do {
                written.append(try await measure(target, name))
            } catch {
                problems.append("\(name) could not be read: \(error)")
            }
        }
        if timed.isEmpty, export.machine.setting.keepsInputs {
            problems.append("The recording has no timed inputs: its video got no frame, or the agent sent none.")
        }
        let entry = TrajectoryEntry(
            id: draft.id, task: draft.task, outcome: draft.outcome, eventCount: built.events.count,
            steps: built.document.steps.count, recording: recording, session: export.document.sessionID,
            machine: export.machine, videos: Self.videos(of: export.index), agent: draft.agent,
            started: draft.started.map(AuditRecord.time) ?? export.index.first { $0.type == .open }?.time,
            ended: draft.ended.map(AuditRecord.time) ?? export.index.last { $0.type == .close }?.time,
            files: written.sorted { $0.path < $1.path }, problems: problems)
        _ = try await create(target, TrajectoryPaths.entry, try entry.json)
        return entry
    }

    // Each inputs file of the recording, checked against its line, with its video's path in the entry.
    private func readInputs(of export: RecordingExport, in folder: String, problems: inout [String])
        -> [(video: String, inputs: [TimedInput])]
    {
        var timed: [(video: String, inputs: [TimedInput])] = []
        for (file, sha256, video) in RecordingFiles.inputs(in: export.index) {
            guard let video else { continue }
            let data: Data
            do {
                data = Data(try files.read(folder + "/" + file, limit: Self.inputsLimit))
            } catch {
                problems.append("\(RecordingFiles.exported(file)) could not be read: \(error)")
                continue
            }
            if let sha256, AuditDigest.sha256Hex(data) != sha256 {
                problems.append("\(RecordingFiles.exported(file)) differs from the recording's index.")
                continue
            }
            var inputs: [TimedInput] = []
            var unread = 0
            for line in data.split(separator: 0x0A) {
                if let input = try? JSONDecoder().decode(TimedInput.self, from: Data(line)) {
                    inputs.append(input)
                } else {
                    unread += 1
                }
            }
            if unread > 0 {
                problems.append("\(unread) lines of \(RecordingFiles.exported(file)) are not inputs.")
            }
            if let dropped = export.index.first(where: { $0.type == .inputs && $0.file == file })?.dropped {
                problems.append("\(dropped) inputs past \(VideoTimeline.maximumInputs) of \(video) were not kept.")
            }
            timed.append((RecordingFiles.exported(video), inputs))
        }
        return timed
    }

    static func videos(of index: [RecordingIndexLine]) -> [TrajectoryEntryVideo] {
        RecordingFiles.videos(in: index).map { video in
            let end = index.last { $0.type == .videoEnd && $0.file == video.file }
            return TrajectoryEntryVideo(
                file: RecordingFiles.exported(video.file), began: end?.began,
                duration: end?.duration.map { Milliseconds(Duration.milliseconds(($0 * 1000).rounded())) },
                frames: end?.frames, width: end?.width, height: end?.height)
        }
    }

    private func create(_ folder: String, _ name: String, _ data: Data) async throws -> TrajectoryEntryFile {
        let sink = try files.createFile(folder + "/" + name)
        do {
            try await sink.write(data)
            return TrajectoryEntryFile(path: name, bytes: UInt64(data.count), sha256: try await sink.finish())
        } catch {
            await sink.cancel()
            throw error
        }
    }

    private func copy(_ path: String, to folder: String, as name: String) async throws -> TrajectoryEntryFile {
        let source = try files.openFile(path)
        let sink: any HostByteSink
        do {
            sink = try files.createFile(folder + "/" + name)
        } catch {
            await source.cancel()
            throw error
        }
        var bytes: UInt64 = 0
        do {
            while let data = try await source.read(upTo: Self.chunk) {
                bytes += UInt64(data.count)
                try await sink.write(data)
            }
            let digest = try await source.finish()
            _ = try await sink.finish()
            return TrajectoryEntryFile(path: name, bytes: bytes, sha256: digest)
        } catch {
            await source.cancel()
            await sink.cancel()
            throw error
        }
    }

    private func measure(_ folder: String, _ name: String) async throws -> TrajectoryEntryFile {
        let source = try files.openFile(folder + "/" + name)
        var bytes: UInt64 = 0
        do {
            while let data = try await source.read(upTo: Self.chunk) {
                bytes += UInt64(data.count)
            }
            return TrajectoryEntryFile(path: name, bytes: bytes, sha256: try await source.finish())
        } catch {
            await source.cancel()
            throw error
        }
    }
}
