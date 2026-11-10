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

    // A recording pushed on the list, at a step when one was asked for.
    public struct Opened: Hashable, Sendable {
        public var id: RecordingID
        public var step: Int?

        public init(id: RecordingID, step: Int? = nil) {
            self.id = id
            self.step = step
        }
    }

    public private(set) var recordings: [RecordingSummary] = []
    public private(set) var isLoaded = false
    public private(set) var problem: (any Error)?
    public var machine: VirtualMachineID?
    public var search = ""
    public var sortOrder = [KeyPathComparator(\RecordingSummary.opened, order: .reverse)]
    // What the stack shows above the list; empty shows the list.
    public var path: [Opened] = []
    public var exported: Exported?
    public var failure: Failure?
    // The name of a machine asked for that has no recording yet, which the picker shows.
    @ObservationIgnored private var askedName: (id: VirtualMachineID, name: String)?
    @ObservationIgnored private let service: any RecordingService
    @ObservationIgnored private let audit: any AuditService
    @ObservationIgnored private let edition: any EditionSource
    @ObservationIgnored private let write: @Sendable (RecordingExport, URL) async throws -> [String]

    // `write` is the export writer the composition root makes over the Mac's files, as `osmates recordings export`'s.
    public init(
        service: any RecordingService, audit: any AuditService, edition: any EditionSource,
        write: @escaping @Sendable (RecordingExport, URL) async throws -> [String]
    ) {
        self.service = service
        self.audit = audit
        self.edition = edition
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

    // Navigating here for a machine shows the list again, filtered to it, without an older search; a recording opens
    // alone on the stack, at its step.
    public func take(_ request: LibraryNavigation.Request, machineName: String? = nil) {
        switch request {
        case .machine(let id):
            path = []
            machine = id
            search = ""
            askedName = id.flatMap { id in machineName.map { (id, $0) } }
        case .recording(let id, let step):
            path = [Opened(id: id, step: step)]
        }
    }

    public var visible: [RecordingSummary] {
        let query = SearchQuery(search)
        return recordings.filter { summary in
            guard machine.map({ $0 == summary.machine }) ?? true else { return false }
            return query.matches([summary.name, summary.client, summary.session, summary.id.description])
        }
        .sorted(using: sortOrder)
    }

    // The machines with a recording in natural order, and one asked for that has none, for the Machine filter.
    public var machines: [(id: VirtualMachineID, name: String)] {
        var seen: [VirtualMachineID: String] = [:]
        for summary in recordings where seen[summary.machine] == nil {
            seen[summary.machine] = summary.name
        }
        if let machine, seen[machine] == nil {
            seen[machine] = askedName.flatMap { $0.id == machine ? $0.name : nil } ?? machine.description
        }
        return MachineOrder.sorted(seen.map { (id: $0.key, name: $0.value) }, name: \.name, id: \.id)
    }

    public func recording(_ id: RecordingID) -> RecordingSummary? {
        recordings.first { $0.id == id }
    }

    // The ATIF folder, as the command line writes it, into a new folder; the edition's, as viewing is not (ADR-0164).
    public func export(_ id: RecordingID, to folder: URL) async {
        do {
            try await edition.require(.recordingExport, .add)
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

// The list's columns sort by these.
extension RecordingSummary {
    public var agent: String { client ?? "" }

    // An open recording is the longest.
    public var length: TimeInterval { (closed ?? .distantFuture).timeIntervalSince(opened) }

    public var steps: Int { calls ?? -1 }
}
