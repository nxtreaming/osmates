import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Nothing of a recording is read until one opens (ADR-0107 point 10).
@MainActor
@Observable
public final class RecordingsModel {
    // What Export… wrote, and what differed or was missing.
    public struct Exported: Identifiable, Sendable {
        public let id = UUID()
        public var recording: RecordingID
        public var folder: URL
        public var steps: Int
        public var files: Int
        public var problems: [String]
        public var notes: [String]
    }

    public struct Failure: Identifiable, Sendable {
        public let id = UUID()
        public var recording: RecordingID
        public var error: any Error
    }

    public private(set) var recordings: [RecordingSummary] = []
    public private(set) var isLoaded = false
    public private(set) var problem: (any Error)?
    public var machine: VirtualMachineID?
    public var search = ""
    // The recording open in the section, which Back closes.
    public var opened: RecordingID?
    public var exported: Exported?
    public var failure: Failure?
    @ObservationIgnored private let service: any RecordingService
    @ObservationIgnored private let audit: any AuditService
    @ObservationIgnored private let write: @Sendable (RecordingExport, URL) async throws -> [String]

    // `write` is the export writer the composition root makes over the Mac's files, as `osmates recordings export`'s.
    public init(
        service: any RecordingService, audit: any AuditService,
        write: @escaping @Sendable (RecordingExport, URL) async throws -> [String]
    ) {
        self.service = service
        self.audit = audit
        self.write = write
    }

    public func load() async {
        do {
            recordings = try await service.recordings(machine: nil).sorted { ($0.opened, $0.id) > ($1.opened, $1.id) }
            problem = nil
            isLoaded = true
        } catch {
            problem = error
        }
    }

    public var visible: [RecordingSummary] {
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        return recordings.filter { summary in
            guard machine.map({ $0 == summary.machine }) ?? true else { return false }
            let text = [summary.name, summary.client ?? "", summary.session ?? "", summary.id.description]
                .joined(separator: " ").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    // The machines with a recording, for the Machine filter.
    public var machines: [(id: VirtualMachineID, name: String)] {
        var seen: [VirtualMachineID: String] = [:]
        var order: [VirtualMachineID] = []
        for summary in recordings where seen[summary.machine] == nil {
            seen[summary.machine] = summary.name
            order.append(summary.machine)
        }
        return order.map { ($0, seen[$0] ?? "") }
    }

    public func recording(_ id: RecordingID) -> RecordingSummary? {
        recordings.first { $0.id == id }
    }

    // The ATIF folder, as the command line writes it, into a new folder.
    public func export(_ id: RecordingID, to folder: URL) async {
        do {
            let export = try await RecordingTrajectory(recordings: service, audit: audit).build(id, paths: .relative)
            let problems = try await write(export, folder) + export.problems
            exported = Exported(
                recording: id, folder: folder, steps: export.document.steps.count, files: export.files.count,
                problems: problems, notes: export.notes)
        } catch {
            failure = Failure(recording: id, error: error)
        }
    }
}
