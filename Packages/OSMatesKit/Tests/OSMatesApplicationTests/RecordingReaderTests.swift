import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Recordings for the app and the command line, in pages of at most 1,000 lines or 4 MiB (ADR-0101 point 14).
@Suite(.timeLimit(.minutes(1))) struct RecordingReaderTests {
    let store = FakeRecordingStore()
    static let date = Date(timeIntervalSince1970: 1_790_000_000)
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code")

    static func machine(_ name: String) -> RecordedMachine {
        RecordedMachine(id: VirtualMachineID(), name: name, system: .linux, engine: .virtualization, setting: .on)
    }

    @discardableResult
    func seed(_ machine: RecordedMachine, lines extra: [Data] = [], closed: Bool = true) throws -> RecordingID {
        let id = RecordingID()
        var index = try RecordingIndexLine.open(at: Self.date, seq: 1, by: Self.actor, machine: machine).line
        index += extra.reduce(Data(), +)
        if closed {
            index += try RecordingIndexLine.close(at: Self.date, reason: .sessionEnded, calls: 3, files: 1, bytes: 9)
                .line
        }
        store.seed(id, machine: machine.id, files: [RecordingFiles.index: index])
        return id
    }

    @Test func listsAMachinesRecordingsAndAll() async throws {
        let dev = Self.machine("dev")
        let web = Self.machine("web")
        let first = try seed(dev)
        try seed(web, closed: false)
        let reader = RecordingReader(store: store)
        #expect(try await reader.recordings(machine: nil).count == 2)
        let listed = try await reader.recordings(machine: "dev")
        #expect(listed.map(\.id) == [first])
        #expect(try await reader.recordings(machine: dev.id.description).map(\.id) == [first])
        let summary = try #require(listed.first)
        #expect(summary.name == "dev" && summary.client == "claude-code" && summary.session == "500@1")
        #expect(summary.reason == .sessionEnded && summary.calls == 3 && summary.opened == Self.date)
        #expect(summary.folder == store.folder(of: first, machine: dev.id) && !summary.isOpen)
        #expect(try await reader.recordings(machine: "web").first?.isOpen == true)
    }

    @Test func pagesTheIndexAt1000LinesOr4MiB() async throws {
        let reader = RecordingReader(store: store)
        let input = try RecordingIndexLine.input(at: Self.date, seq: 2, pointer: [], more: 0).line
        let id = try seed(Self.machine("dev"), lines: Array(repeating: input, count: 2_498))
        var query = RecordingIndexQuery(id: id)
        var counts: [Int] = []
        repeat {
            let page = try await reader.recordingIndex(query)
            counts.append(page.lines.count)
            #expect(!page.isOpen)
            query.after = page.next ?? -1
        } while query.after >= 0
        #expect(counts == [1000, 1000, 500])

        var big = RecordingIndexLine(type: .missed, at: Self.date)
        big.reason = String(repeating: "x", count: 1_500_000)
        let large = try seed(Self.machine("big"), lines: Array(repeating: try big.line, count: 3))
        let first = try await reader.recordingIndex(RecordingIndexQuery(id: large))
        #expect(first.lines.count == 3 && first.next == 3, "the open line and two of 1.5 MB")
        await #expect(throws: ServiceError.self) {
            try await reader.recordingIndex(RecordingIndexQuery(id: id, limit: 1001))
        }
    }

    @Test func refusesAnUnknownRecording() async throws {
        let reader = RecordingReader(store: store)
        let unknown = RecordingID()
        await #expect(throws: ServiceError.noSuchRecording(unknown.description)) {
            try await reader.recordingIndex(RecordingIndexQuery(id: unknown))
        }
    }
}
