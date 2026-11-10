import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// Earlier sessions' recordings remain available in the list, stack and export (ADR-0107 point 10).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RecordingsModelTests {
    static let dev = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, setting: .on)
    static let build = RecordedMachine(
        id: VirtualMachineID(), name: "build", system: .windows, engine: .hypervisor, setting: .on)

    final class Written: Sendable {
        let exports = Mutex<[(RecordingID, URL)]>([])
    }

    let store = FakeRecordingStore()
    let auditStore = FakeAuditStore()
    let written = Written()
    let edition = FakeEditionSource(.beta)

    func seed(
        _ machine: RecordedMachine, client: String, at seconds: TimeInterval, minutes: Double = 1, calls: Int = 0
    ) throws -> RecordingID {
        let id = RecordingID()
        let date = Date(timeIntervalSince1970: seconds)
        let actor = AuditActor(kind: .agent, session: "500@\(Int(seconds))", client: client)
        let index =
            try RecordingIndexLine.open(at: date, seq: 1, by: actor, machine: machine).line
            + RecordingIndexLine.close(
                at: date.addingTimeInterval(minutes * 60), reason: .sessionEnded, calls: calls, files: 0, bytes: 0
            )
            .line
        store.seed(id, machine: machine.id, files: [RecordingFiles.index: index])
        return id
    }

    func model() async -> RecordingsModel {
        let written = written
        let model = RecordingsModel(
            service: RecordingReader(store: store),
            audit: AuditReader(
                store: auditStore, heads: FakeAuditHeads(),
                snapshot: { AuditSnapshot(file: nil, length: 0, head: nil, time: .now) }),
            edition: edition,
            write: { export, folder in
                written.exports.withLock { $0.append((export.id, folder)) }
                return ["images/abc.png differs from the index."]
            })
        await model.load()
        return model
    }

    @Test func listsNewestFirst() async throws {
        let old = try seed(Self.dev, client: "claude-code", at: 1_000)
        let new = try seed(Self.build, client: "codex", at: 2_000)
        let model = await model()
        #expect(model.visible.map(\.id) == [new, old])
        #expect(model.machines.map(\.name) == ["build", "dev"])
    }

    @Test func filtersByMachineAndSearch() async throws {
        let dev = try seed(Self.dev, client: "claude-code", at: 1_000)
        let build = try seed(Self.build, client: "codex", at: 2_000)
        let model = await model()
        model.machine = Self.dev.id
        #expect(model.visible.map(\.id) == [dev])
        model.machine = nil
        model.search = "CODEX"
        #expect(model.visible.map(\.id) == [build])
        model.search = "\(dev.description)"
        #expect(model.visible.map(\.id) == [dev])
        model.search = "claude dev"
        #expect(model.visible.map(\.id) == [dev], "every word, in any field")
    }

    @Test func sortsByEachColumn() async throws {
        let dev = try seed(Self.dev, client: "claude-code", at: 1_000, minutes: 30, calls: 3)
        let build = try seed(Self.build, client: "codex", at: 2_000, minutes: 5, calls: 40)
        let model = await model()
        #expect(model.visible.map(\.id) == [build, dev], "newest first")
        model.sortOrder = [KeyPathComparator(\.name)]
        #expect(model.visible.map(\.id) == [build, dev])
        model.sortOrder = [KeyPathComparator(\.agent, order: .reverse)]
        #expect(model.visible.map(\.id) == [build, dev])
        model.sortOrder = [KeyPathComparator(\.length)]
        #expect(model.visible.map(\.id) == [build, dev])
        model.sortOrder = [KeyPathComparator(\.steps)]
        #expect(model.visible.map(\.id) == [dev, build])
    }

    // Navigating here for a machine shows the list filtered to it, without the recording open before or an older
    // search; a recording opens alone, at its step.
    @Test func takesWhatNavigationAsks() async throws {
        let dev = try seed(Self.dev, client: "claude-code", at: 1_000)
        _ = try seed(Self.build, client: "codex", at: 2_000)
        let model = await model()
        model.take(.recording(dev, step: 3))
        #expect(model.path == [RecordingsModel.Opened(id: dev, step: 3)])
        model.search = "codex"
        let other = VirtualMachineID()
        model.take(.machine(other), machineName: "fresh")
        #expect(model.path.isEmpty && model.machine == other && model.search.isEmpty)
        #expect(model.visible.isEmpty)
        #expect(model.machines.map(\.name) == ["build", "dev", "fresh"], "one asked for without a recording too")
        model.take(.machine(nil))
        #expect(model.machine == nil && model.visible.count == 2)
    }

    @Test func exportsThroughTheWriterAndReportsProblems() async throws {
        let id = try seed(Self.dev, client: "claude-code", at: 1_000)
        let model = await model()
        let folder = URL(filePath: "/tmp/export-\(UUID().uuidString)")
        await model.export(id, to: folder)
        #expect(
            written.exports.withLock { $0.map(\.0) } == [id] && written.exports.withLock { $0.map(\.1) } == [folder])
        let exported = try #require(model.exported)
        #expect(exported.recording == id && exported.folder == folder)
        #expect(exported.problems.contains("images/abc.png differs from the index."))
        #expect(exported.problems.contains("The trail has no record of the recording's close."))
        await model.export(RecordingID(), to: folder)
        #expect(model.failure != nil)
    }

    // Exporting is Pro's; the list and its recordings stay readable (ADR-0164).
    @Test func anExportWithoutTheEditionWritesNothing() async throws {
        let id = try seed(Self.dev, client: "claude-code", at: 1_000)
        let lapsed = Entitlement.free(.account, lapse: .unreadable)
        edition.set(lapsed)
        let model = await model()

        await model.export(id, to: URL(filePath: "/tmp/export-\(UUID().uuidString)"))

        #expect(written.exports.withLock { $0.isEmpty })
        #expect(model.exported == nil)
        #expect(model.failure?.error as? ServiceError == .editionRequired(.recordingExport, lapsed))
        await model.load()
        #expect(model.recordings.map(\.id) == [id])
    }
}
