import Foundation
import OSMatesDomain

// Serves recordings to the app and the command line in pages, beside the recorder (ADR-0101 point 14).
public struct RecordingReader: RecordingService, Sendable {
    private let store: any RecordingStore

    public init(store: any RecordingStore) {
        self.store = store
    }

    // A machine by its name or identifier, as the recording's open line names it.
    public func recordings(machine: String?) async throws -> [RecordingSummary] {
        try store.list().filter { recording in
            guard let machine else { return true }
            return recording.machine.description.caseInsensitiveCompare(machine) == .orderedSame
                || recording.open?.machine?.name == machine
        }
        .map(summary)
        .sorted { ($0.opened, $0.id) < ($1.opened, $1.id) }
    }

    public func recordingIndex(_ query: RecordingIndexQuery) async throws -> RecordingIndexPage {
        guard (1...RecordingIndexQuery.maximumLimit).contains(query.limit), query.after >= 0 else {
            throw ServiceError.invalidInput(
                "A page holds 1 to \(RecordingIndexQuery.maximumLimit) lines, after none or more.")
        }
        return try store.index(
            of: query.id, after: query.after, limit: query.limit, maxBytes: RecordingIndexQuery.maximumBytes)
    }

    private func summary(_ recording: StoredRecording) -> RecordingSummary {
        RecordingSummary(
            id: recording.id, machine: recording.machine,
            name: recording.open?.machine?.name ?? recording.machine.description,
            client: recording.open?.by?.client, session: recording.open?.by?.session, opened: recording.opened,
            closed: recording.close?.date, reason: recording.close?.closeReason, calls: recording.close?.calls,
            bytes: recording.bytes, folder: store.folder(of: recording.id, machine: recording.machine))
    }
}
