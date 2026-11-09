import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A recorded session as the recorder writes it, the trail beside it, and its files on a Mac in memory, which the app
// reads only through RecordingFileReader (ADR-0107 points 10 to 12).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RecordingModelTests {
    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1)))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on)
    static let screen = Screenshot(
        png: Data("png bytes".utf8), width: 1280, height: 800,
        frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 4))

    let auditStore = FakeAuditStore()
    let store = FakeRecordingStore()
    let source = FakeRecordingSource()
    let files = FakeHostFileSystem()
    let trail: AuditTrail
    let recorder: SessionRecorder
    let quickLook = URL(filePath: "/tmp/com.osmates.OSMates/Recording Screens", directoryHint: .isDirectory)
    // Each read moves it a millisecond, so a step comes milliseconds before the recording it opens.
    let time = Locked(Date.now)

    init() {
        let now: @Sendable () -> Date = { [time] in
            time.withLock { date in
                date += 0.001
                return date
            }
        }
        trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"), now: now)
        recorder = SessionRecorder(store: store, source: source, audit: trail, now: now)
        source.add(Self.machine)
    }

    @discardableResult
    func request(
        _ tool: String, _ id: String, _ op: String, startsJob: Bool = false, reply: RecordedReply = .ok
    ) async throws -> AuditTicket {
        let machine = AuditMachine(name: "dev")
        let ticket = try #require(
            try await trail.begin(
                AuditCall(op: op, machine: machine, startsJob: startsJob), by: Self.actor,
                tool: AuditToolCall(name: tool, call: id)))
        let seq = try #require(ticket.seq)
        await recorder.willServe(
            RecordedCall(
                session: Self.session, actor: Self.actor, machine: machine, seq: seq,
                tool: AuditToolCall(name: tool, call: id), op: op, startsJob: startsJob,
                program: startsJob ? "/bin/sh" : nil))
        await recorder.served(seq, reply)
        await trail.end(ticket, .ok, detail: [:])
        return ticket
    }

    func exec(_ output: String) async throws -> JobID {
        let ticket = try await request("vm_exec", "3", "exec", startsJob: true)
        let job = JobID()
        await recorder.output(ticket, job: job, .standardOutput, Data(output.utf8))
        let status = JobStatus(
            id: job, kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 0)))
        await trail.jobEnded(status, ticket: ticket)
        await recorder.jobEnded(ticket, status)
        return job
    }

    var id: RecordingID {
        get throws { try #require(store.ids.first) }
    }

    // The recording's files where the app finds them.
    func publish() throws -> URL {
        let id = try id
        let folder = store.folder(of: id, machine: Self.machine.id)
        for file in store.files(of: id) {
            files[file: folder.appending(path: file).path(percentEncoded: false)] = store.data(file, of: id)
        }
        return folder
    }

    func model(reader: RecordingFileReader? = nil) async throws -> RecordingModel {
        let trail = trail
        let model = RecordingModel(
            id: try id, recordings: RecordingReader(store: store),
            audit: AuditReader(store: auditStore, heads: FakeAuditHeads(), snapshot: { await trail.snapshot() }),
            reader: reader ?? RecordingFileReader(files: files), files: files, quickLookFolder: quickLook)
        await model.load()
        return model
    }

    // A screenshot, a step that changed nothing, and a program's output.
    func session() async throws {
        await trail.open()
        try await request("screen_capture", "1", "screenshot", reply: .screenshot(Self.screen))
        try await request("vm_info", "2", "info")
        _ = try await exec("hello \u{1B}[31mred\u{1B}[0m\n")
        await recorder.sessionEnded(Self.session)
    }

    @Test func oneStepPerToolCallWithItsScreen() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        let steps = model.steps.filter { !$0.isSystem }
        #expect(steps.map(\.name) == ["screen_capture", "vm_info", "vm_exec"])
        #expect(steps.map(\.callID) == ["1", "2", "3"])
        let capture = try #require(steps.first)
        #expect(capture.media.first == .screen && !capture.unchanged)
        guard case .verified(let data, let width, let height)? = await model.screen(of: capture) else {
            Issue.record("the screen was not read")
            return
        }
        #expect(data == Self.screen.png && width == 1280 && height == 800)
        #expect(model.problem == nil && model.export?.problems.isEmpty == true)
    }

    @Test func anUnchangedStepShowsTheNewestScreen() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        let info = try #require(model.steps.first { $0.name == "vm_info" })
        #expect(info.unchanged && info.screens == model.steps.first { $0.name == "screen_capture" }?.screens)
    }

    @Test func aScreenThatDiffersIsNotDecoded() async throws {
        try await session()
        let folder = try publish()
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        let file = try #require(capture.screens.first)
        files[file: folder.appending(path: file).path(percentEncoded: false)] = Data("other bytes".utf8)
        guard case .unavailable(let error)? = await model.screen(of: capture) else {
            Issue.record("a screen that differs was given")
            return
        }
        #expect(error as? RecordingFileProblem == .differs(file))
    }

    @Test func aLinkInTheFolderIsNotFollowed() async throws {
        try await session()
        let folder = try publish()
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        files.addLink(folder.appending(path: "screens").path(percentEncoded: false))
        guard case .unavailable(let error)? = await model.screen(of: capture) else {
            Issue.record("a screen behind a link was read")
            return
        }
        #expect(error as? RecordingFileProblem == .notPlain(try #require(capture.screens.first)))
    }

    @Test func castsBecomeText() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        let exec = try #require(model.steps.first { $0.name == "vm_exec" })
        #expect(exec.media.contains(.output))
        guard case .text(let text)? = await model.output(of: exec) else {
            Issue.record("no output")
            return
        }
        #expect(text.lines.first == .text("hello red"))
        #expect(
            !text.lines.contains { line in
                if case .text(let words) = line { words.contains("\u{1B}") } else { false }
            })
        #expect(!text.isCut)
    }

    @Test func aCutCastSaysSo() async throws {
        await trail.open()
        _ = try await exec(String(repeating: "x", count: 100) + "\n" + String(repeating: "y", count: 100) + "\n")
        await recorder.sessionEnded(Self.session)
        _ = try publish()
        let model = try await model(reader: RecordingFileReader(files: files, castShown: 200))
        let exec = try #require(model.steps.first { $0.name == "vm_exec" })
        guard case .text(let text)? = await model.output(of: exec) else {
            Issue.record("no output")
            return
        }
        #expect(text.isCut)
        #expect(!text.lines.contains(.text(String(repeating: "y", count: 100))))
    }

    // Every step has its details: the call, its outcome and each request osmatesd ran for it.
    @Test func everyStepHasItsDetails() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        #expect(model.steps.allSatisfy { $0.media.last == .details })
        let info = try #require(model.steps.first { $0.name == "vm_info" })
        #expect(info.callID == "2" && info.requests.map(\.op) == ["info"])
        #expect(info.requests.first?.outcome?.result == .ok && info.result == .ok)
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        #expect(capture.media == [.screen, .details], "a step without a tree has no Tree tab")
    }

    @Test func treesDecodeWithEscapedStrings() async throws {
        await trail.open()
        let tree = AccessibilityTree(
            displayWidth: 1280, displayHeight: 800, scope: .focused,
            elements: [
                AccessibilityElement(
                    ref: "abcde1", depth: 0, role: .window, native: "AXWindow", name: "Notes \u{202E}txt.exe",
                    value: "line\u{7}")
            ], walked: 1)
        try await request("screen_elements", "1", "accessibilityTree", reply: .tree(tree))
        await recorder.sessionEnded(Self.session)
        _ = try publish()
        let model = try await model()
        let step = try #require(model.steps.first { $0.name == "screen_elements" })
        #expect(step.media.contains(.tree))
        guard case .tree(let read)? = await model.tree(of: step) else {
            Issue.record("no tree")
            return
        }
        #expect(read.first?.element.name == "Notes \\u{202e}txt.exe")
        #expect(read.first?.element.value == "line\\u{7}")
    }

    func treeStep(_ elements: [AccessibilityElement]) async throws -> (RecordingModel, RecordingModel.Step) {
        await trail.open()
        let tree = AccessibilityTree(
            displayWidth: 1280, displayHeight: 800, scope: .focused, elements: elements, walked: elements.count)
        try await request("screen_elements", "1", "accessibilityTree", reply: .tree(tree))
        await recorder.sessionEnded(Self.session)
        _ = try publish()
        let model = try await model()
        return (model, try #require(model.steps.first { $0.name == "screen_elements" }))
    }

    func element(_ index: Int, depth: Int) -> AccessibilityElement {
        AccessibilityElement(
            ref: "abcde\(index)", depth: depth, role: .group, native: "AXGroup", name: "e\(index)")
    }

    @Test func treesBecomeAnOutlineByDepth() async throws {
        let depths = [0, 1, 2, 1, 0, 1]
        let (model, step) = try await treeStep(depths.enumerated().map { element($0.offset, depth: $0.element) })
        guard case .tree(let roots)? = await model.tree(of: step) else {
            Issue.record("no tree")
            return
        }
        #expect(roots.map(\.id) == [0, 4])
        #expect(roots.first?.children?.map(\.id) == [1, 3])
        #expect(roots.first?.children?.first?.children?.map(\.id) == [2])
        #expect(roots.first?.children?.last?.children == nil)
        #expect(roots.last?.children?.map(\.id) == [5])
    }

    // A tree file another process rewrote with its index, deeper than any capture lets through, is refused.
    @Test func aTreeOfAShapeNoCaptureHasIsRefused() async throws {
        let (model, step) = try await treeStep([element(0, depth: 0), element(1, depth: 1)])
        let file = try #require(step.trees.first)
        let deep = AccessibilityTree(
            displayWidth: 1280, displayHeight: 800, scope: .focused,
            elements: (0..<150).map { element($0, depth: $0) }, walked: 150)
        let data = try JSONEncoder().encode(deep)
        store.setData(data, of: file, of: try id)
        var index = try #require(model.export?.index)
        let at = try #require(index.firstIndex { $0.type == .tree && $0.file == file })
        index[at].sha256 = AuditDigest.sha256Hex(data)
        index[at].bytes = UInt64(data.count)
        store.setData(
            try index.reduce(Data()) { $0 + (try $1.line) }, of: RecordingFiles.index, of: try id)
        _ = try publish()
        let reread = try await self.model()
        let again = try #require(reread.steps.first { $0.name == "screen_elements" })
        guard case .unavailable(let error)? = await reread.tree(of: again) else {
            Issue.record("a tree 150 deep was outlined")
            return
        }
        #expect(error is AccessibilityError, "\(error)")
    }

    @Test func anOpenRecordingSaysSoAndReloads() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        _ = try publish()
        let model = try await model()
        #expect(model.isOpen && model.export?.problems.contains { $0.hasPrefix("The recording is open") } == true)
        #expect(model.steps.filter { !$0.isSystem }.count == 1)
        try await request("vm_info", "2", "info")
        await model.load()
        #expect(model.steps.filter { !$0.isSystem }.count == 2)
    }

    @Test func theIndexDifferingFromTheTrailIsAProblem() async throws {
        try await session()
        let id = try id
        let index = try #require(store.data(RecordingFiles.index, of: id))
        store.setData(
            Data(String(decoding: index, as: UTF8.self).replacing("500@1", with: "501@1").utf8),
            of: RecordingFiles.index, of: id)
        _ = try publish()
        let model = try await model()
        #expect(model.export?.problems.contains { $0.hasPrefix("The index differs from the trail") } == true)
    }

    @Test func quickLookCopiesAreNamedAfterTheStepAndGo() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        let copy = try #require(try await model.quickLookCopy(of: capture))
        #expect(copy.deletingLastPathComponent() == quickLook)
        #expect(copy.lastPathComponent == "dev step \(capture.id).png")
        #expect(files[file: copy.path(percentEncoded: false)] == Self.screen.png)
        model.close()
        #expect(files[file: copy.path(percentEncoded: false)] == nil)
        #expect(files.removed == [copy.path(percentEncoded: false)])
    }

    @Test func aScreenTheIndexDoesNotDescribeIsNotRead() async throws {
        try await session()
        _ = try publish()
        let model = try await model()
        var capture = try #require(model.steps.first { $0.name == "screen_capture" })
        capture.screens = ["screens/elsewhere.png"]
        guard case .unavailable(let error)? = await model.screen(of: capture) else {
            Issue.record("a screen without its index line was read")
            return
        }
        #expect(error as? RecordingFileProblem == .notInIndex("screens/elsewhere.png"))
    }

    // MARK: - Video

    // A display's video from a second before the session to a minute after it, where the app finds it.
    func video(_ data: Data, sha256: String? = nil, ends: Bool = true) throws -> Date {
        let id = try id
        let start = try opened(id)
        let line = RecordingIndexLine.video(at: start, file: "video-1.mp4")
        var index = try #require(store.data(RecordingFiles.index, of: id))
        index += try line.line
        if ends {
            index += try RecordingIndexLine.videoEnd(
                at: start.addingTimeInterval(61), file: "video-1.mp4", end: .closed, summary: nil,
                bytes: UInt64(data.count), sha256: sha256 ?? AuditDigest.sha256Hex(data)
            ).line
        }
        store.setData(index, of: RecordingFiles.index, of: id)
        let folder = try publish()
        files[file: folder.appending(path: "video-1.mp4").path(percentEncoded: false)] = data
        // The start as the index holds it, in whole milliseconds, which the app reads.
        return try #require(line.date)
    }

    func opened(_ id: RecordingID) throws -> Date {
        let index = try #require(store.data(RecordingFiles.index, of: id))
        let open = try RecordingIndexLine.parse(try #require(AuditLine.lines(of: index).lines.first))
        return try #require(open.date).addingTimeInterval(-1)
    }

    @Test func aStepInAVideosSpanPlaysAtItsTime() async throws {
        try await session()
        let start = try video(Data(repeating: 7, count: 4096))
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        #expect(capture.media.contains(.video))
        let state = await model.video(of: capture)
        guard case .ready(let url, let at)? = state else {
            Issue.record("no video: \(String(describing: state))")
            return
        }
        #expect(url.lastPathComponent == "video-1.mp4")
        #expect(abs(at - (try #require(capture.time)).timeIntervalSince(start)) < 0.001)
        let reads = files.opened.count
        _ = await model.video(of: capture)
        #expect(files.opened.count == reads, "a video is hashed once")
    }

    @Test func aVideoWithoutItsEndIsNotOffered() async throws {
        try await session()
        _ = try video(Data(repeating: 7, count: 4096), ends: false)
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        #expect(!capture.media.contains(.video))
        #expect(await model.video(of: capture) == nil)
    }

    @Test func aVideoThatDiffersIsNotPlayed() async throws {
        try await session()
        _ = try video(Data(repeating: 7, count: 4096), sha256: AuditDigest.sha256Hex(Data("other".utf8)))
        let model = try await model()
        let capture = try #require(model.steps.first { $0.name == "screen_capture" })
        guard case .unavailable(let error)? = await model.video(of: capture) else {
            Issue.record("a video that differs was given")
            return
        }
        #expect(error as? RecordingFileProblem == .differs("video-1.mp4"), "\(error)")
    }
}
