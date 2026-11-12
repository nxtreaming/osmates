import AppKit
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Activity and Recordings as the library's detail shows them, at its default and smallest widths. The window's
// toolbar, menus and a selected row's emphasis do not draw here: Activity's toolbar controls draw in a row of their
// own.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct ActivityRecordingsScreenshots {
    static let size = CGSize(width: 820, height: 640)
    static let smallest = CGSize(width: 460, height: 480)
    static let inspector = CGSize(width: 320, height: 640)

    let screenshots = Screenshots()

    @Test func activity() async throws {
        let fixtures = try await AgentsFixtures.activity()
        let model: ActivityModel = fixtures.model
        try await shoot(fixtures, "default")
        let row = try #require(model.rows.first { $0.tool?.name == "vm_exec" && $0.outcome == .failed })
        let inspector = RecordInspector(row: row)
            .environment(model)
            .environment(\.agentsHandlers, AgentsHandlers())
        try await expect(
            inspector, surface: "activity-inspector", state: "default", sizes: [(Self.inspector, false)])
        try await toolbar(fixtures, "default")
        model.filter.search = "zzz"
        try await shoot(fixtures, "filtered-empty")
        model.filter.search = ""
        model.filter.session = AgentsFixtures.claude.session
        try await shoot(fixtures, "session")
        try await toolbar(fixtures, "session")
        model.filter.session = nil
        try await otherMachine(fixtures, "default")
        // The sheet's closing forgets what it read.
        await model.readOtherMachines()
        guard case .read(let machines)? = model.otherMachines else {
            Issue.record("Other Machine… read nothing")
            return
        }
        let deleted = try #require(machines.first { $0.deleted != nil })
        model.show(machine: deleted.id, names: Set(deleted.names))
        model.endOtherMachines()
        try await toolbar(fixtures, "deleted-machine")
        model.machineChoice = .all

        let empty = try await AgentsFixtures.activity(written: false)
        try await shoot(empty, "empty")

        let unlisted = try await AgentsFixtures.activity(listsMachines: false)
        try await otherMachine(unlisted, "problem")
    }

    // The sheet once it read the trail's machines, or failed to.
    private func otherMachine(_ fixtures: AgentsFixtures, _ state: String) async throws {
        await fixtures.model.readOtherMachines()
        let view = OtherMachineView(model: fixtures.model) {}
            .environment(fixtures.model)
        try await expect(
            view, surface: "activity-other-machine", state: state,
            sizes: [(OtherMachineView.idealSize, false), (OtherMachineView.minimumSize, true)])
    }

    @Test func recordings() async throws {
        let fixtures = try await AgentsFixtures.recordings()
        try await shootRecordings(fixtures, "list") { RecordingsView() }
        try await shootRecordings(fixtures, "default", surface: "recording") {
            RecordingView(opened: RecordingsModel.Opened(id: fixtures.recorded))
        }
        let windows = try await AgentsFixtures.recordings(name: "windows", system: .windows, engine: .hypervisor)
        try await shootRecordings(windows, "own-engine", surface: "recording") {
            RecordingView(opened: RecordingsModel.Opened(id: windows.recorded))
        }
        let empty = try await AgentsFixtures.recordings(seeded: false)
        try await shootRecordings(empty, "empty") { RecordingsView() }
    }

    // The toolbar's controls in a row, as the window's toolbar holds them.
    private func toolbar(_ fixtures: AgentsFixtures, _ state: String) async throws {
        // A toolbar hides a picker's label and shows a toggle as a button.
        let view = HStack {
            ActivityRangePicker()
            ActivityMachinePicker(isChoosingOther: .constant(false))
            ActivityFromPicker()
            ActivityProblemsToggle()
                .toggleStyle(.button)
            if fixtures.model.filter.session != nil {
                ActivityAllSessionsButton()
            }
        }
        .labelsHidden()
        .fixedSize()
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .environment(fixtures.model)
        try await expect(
            view, surface: "activity-toolbar", state: state, sizes: [(CGSize(width: 1000, height: 56), false)])
    }

    private func shoot(_ fixtures: AgentsFixtures, _ state: String) async throws {
        await fixtures.model.waitForRows()
        let view = ActivityView(isInspectorShown: .constant(false))
            .environment(fixtures.model)
            .environment(\.agentsHandlers, AgentsHandlers())
        try await expect(view, surface: "activity", state: state)
    }

    private func shootRecordings(
        _ fixtures: AgentsFixtures.Recordings, _ state: String, surface: String = "recordings",
        _ view: () -> some View
    ) async throws {
        let shown = view()
            .environment(fixtures.model)
            .environment(
                \.agentsHandlers,
                AgentsHandlers(
                    recording: { _ in fixtures.recording() }, screenImage: AgentsFixtures.image,
                    machines: [(id: VirtualMachineID(), name: "ubuntu")]))
        try await expect(shown, surface: surface, state: state)
    }

    private func expect(
        _ view: some View, surface: String, state: String,
        sizes: [(CGSize, Bool)] = [(Self.size, false), (Self.smallest, true)]
    ) async throws {
        for (size, small) in sizes {
            var drawn: [NSView] = []
            for appearance in Screenshots.Appearance.allCases {
                drawn.append(try await AgentsFixtures.settled(view, size: size, appearance: appearance))
            }
            let shots = try await screenshots.shoot(
                { drawn.isEmpty ? NSView() : drawn.removeFirst() }, surface: surface, state: state, size: size,
                small: small)
            try #require(shots.count == Screenshots.Appearance.allCases.count)
            for shot in shots {
                #expect(!shot.windowWasShown, "\(shot.name)")
                #expect(shot.png.count > 1_000, "\(shot.name)")
            }
        }
    }
}

// Synthetic trail and recordings keep personal data out of screenshots.
@MainActor
final class AgentsFixtures {
    static let claude = AuditActor(
        kind: .agent, session: "41207@1793944800", client: "claude-code", clientKind: "team",
        organization: "Anthropic PBC")
    static let codex = AuditActor(
        kind: .agent, session: "41388@1793945100", client: "codex", clientKind: "team", organization: "OpenAI")
    static let codexCommand = AuditActor(
        kind: .cli, session: "42015@1793946300", client: "codex", clientKind: "team", organization: "OpenAI")
    static let person = AuditActor(kind: .app)

    // From noon of 6 November 2026 in UTC, the day's start in this Mac's time zone.
    nonisolated static func day(_ hour: Int, _ minute: Int, daysBefore: Int = 0) -> Date {
        let noon = Date(timeIntervalSince1970: 1_793_966_400 - TimeInterval(daysBefore * 24 * 3600))
        return Calendar.current.startOfDay(for: noon).addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }

    nonisolated static let now = day(14, 30)

    struct Entry {
        var at: Date
        var machine: String
        var by: AuditActor
        // A tool for an agent's call, an op for the person's.
        var action: String
        var outcome: AuditOutcome = .ok
    }

    static let refused = AuditOutcome(.refused, error: "notAllowed", text: "This client may not use this machine.")
    static let failed = AuditOutcome(.failed, error: "timedOut", text: "The guest did not answer in time.")

    // Oldest first, as the trail writes them.
    static let entries: [Entry] = [
        Entry(at: day(9, 12), machine: "fedora", by: person, action: "startMachine"),
        Entry(at: day(9, 13), machine: "ubuntu", by: claude, action: "vm_start"),
        Entry(at: day(9, 13), machine: "ubuntu", by: claude, action: "control_acquire"),
        Entry(at: day(9, 14), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(9, 15), machine: "ubuntu", by: claude, action: "vm_exec", outcome: failed),
        Entry(at: day(9, 21), machine: "debian", by: codex, action: "vm_start"),
        Entry(at: day(9, 22), machine: "debian", by: codex, action: "screen_capture"),
        Entry(at: day(9, 22), machine: "debian", by: codex, action: "type_text"),
        Entry(at: day(9, 23), machine: "debian", by: codex, action: "vm_exec", outcome: refused),
        Entry(at: day(9, 40), machine: "debian", by: person, action: "createSnapshot"),
        Entry(at: day(10, 2), machine: "ubuntu", by: claude, action: "vm_write_file"),
        Entry(at: day(10, 3), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(11, 18), machine: "fedora", by: codexCommand, action: "screen_capture"),
        Entry(at: day(11, 19), machine: "fedora", by: codexCommand, action: "input_actions"),
        Entry(at: day(12, 5), machine: "ubuntu", by: claude, action: "vm_snapshot"),
        Entry(at: day(12, 6), machine: "debian", by: codex, action: "type_text", outcome: failed),
        Entry(at: day(13, 1), machine: "ubuntu", by: person, action: "changeSetting"),
        Entry(at: day(13, 2), machine: "fedora", by: claude, action: "vm_start", outcome: refused),
        Entry(at: day(13, 30), machine: "debian", by: codex, action: "screen_text"),
        Entry(at: day(13, 44), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(14, 2), machine: "debian", by: codex, action: "screen_capture"),
        Entry(at: day(14, 10), machine: "fedora", by: person, action: "stop"),
        Entry(at: day(14, 21), machine: "ubuntu", by: claude, action: "vm_read_file"),
        Entry(at: day(14, 28), machine: "debian", by: codex, action: "vm_snapshot"),
    ]

    let clock = Locked(AgentsFixtures.day(8, 0, daysBefore: 1))
    // What Activity reads as now.
    let today = Locked(AgentsFixtures.now)
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let trail: AuditTrail
    let supervisor: VirtualMachineSupervisor
    let recordingStore = FakeRecordingStore()
    var machines: [String: VirtualMachineID] = [:]
    let model: ActivityModel

    // Without `listsMachines`, osmatesd cannot list the trail's machines.
    private init(listsMachines: Bool) {
        let (clock, today) = (clock, today)
        let trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "alex"),
            now: { clock.value })
        self.trail = trail
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore()), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, poll: .milliseconds(20))
        model = ActivityModel(
            audit: listsMachines ? reader : Unlisted(reader: reader), machines: supervisor,
            recordings: RecordingReader(store: recordingStore), words: ActivityWords.rowWords,
            now: { today.value })
    }

    // The trail's records, and its machines' list failing as the XPC client's would while osmatesd restarts.
    struct Unlisted: AuditService {
        struct Interrupted: Error, CustomStringConvertible {
            var description: String { "Cannot connect to osmatesd: the connection was interrupted." }
        }

        let reader: AuditReader

        func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
            try await reader.auditRecords(query)
        }

        func auditMachines() async throws -> [AuditedMachine] {
            throw Interrupted()
        }

        func verifyAudit() async throws -> AuditVerification {
            try await reader.verifyAudit()
        }
    }

    static func activity(written: Bool = true, listsMachines: Bool = true) async throws -> AgentsFixtures {
        let fixtures = AgentsFixtures(listsMachines: listsMachines)
        try await fixtures.make(written: written)
        return fixtures
    }

    private func make(written: Bool) async throws {
        for name in ["ubuntu", "debian", "fedora"] {
            let made = try await supervisor.createMachine(
                MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30))
            machines[name] = made.id
        }
        await trail.open()
        if written {
            try await writeClone()
            await trail.session(Self.claude, opened: true, detail: [:])
            for (index, entry) in Self.entries.enumerated() {
                try await record(entry, index: index)
            }
        }
        await model.load()
        await model.waitForRows()
    }

    // A throwaway clone an agent made and deleted yesterday.
    private func writeClone() async throws {
        let configuration = MachineConfiguration(
            name: "ubuntu-clone-1", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "alex"), isEphemeral: true)
        let created = Self.day(16, 40, daysBefore: 1)
        trail.note(
            .event(
                VirtualMachineEvent(
                    sequence: 1, machine: configuration.id, name: configuration.name, date: created, kind: .created),
                configuration))
        try await written(1)
        clock.withLock { $0 = created.addingTimeInterval(30) }
        let machine = AuditMachine(id: configuration.id, name: configuration.name)
        let ticket = try await trail.begin(
            AuditCall(op: "perform", machine: machine), by: Self.claude, tool: AuditToolCall(name: "vm_exec", call: "1")
        )
        await trail.end(ticket, .ok, detail: [:])
        trail.note(
            .event(
                VirtualMachineEvent(
                    sequence: 2, machine: configuration.id, name: configuration.name,
                    date: created.addingTimeInterval(60), kind: .deleted), nil))
        try await written(4)
        clock.withLock { $0 = Self.day(9, 0) }
    }

    // Until `records` more lines than the trail's first are in.
    private func written(_ records: Int) async throws {
        for _ in 0..<500 {
            let lines = store.files.values.reduce(0) { $0 + $1.data.split(separator: UInt8(ascii: "\n")).count }
            if lines >= records + 1 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the trail holds fewer than \(records) records")
    }

    private func record(_ entry: Entry, index: Int) async throws {
        clock.withLock { $0 = entry.at }
        let machine = AuditMachine(id: machines[entry.machine], name: entry.machine)
        let isPerson = entry.by.kind == .app
        let tool = isPerson ? nil : AuditToolCall(name: entry.action, call: String(index + 2))
        let ticket = try await trail.begin(
            AuditCall(op: isPerson ? entry.action : "perform", machine: machine), by: entry.by, tool: tool)
        clock.withLock { $0 = entry.at.addingTimeInterval(entry.outcome.result == .failed ? 30 : 1) }
        await trail.end(ticket, entry.outcome, detail: [:])
    }

    // SwiftUI fills tables and runs a view's tasks, the loads among them, on later turns of the main queue, which the
    // harness's own turns do not reach; moved into the harness's window, the view would load again. It is drawn here
    // once settled at `size`, the harness's 2x, and the harness shoots that image as it is. The hosting view takes the
    // size it is given, as the harness's own does, not one its content asks for.
    static func settled(_ view: some View, size: CGSize, appearance: Screenshots.Appearance) async throws -> NSView {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance.name)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        window.contentView = content
        defer { window.close() }
        for _ in 0..<20 {
            content.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        window.displayIfNeeded()
        #expect(!window.isVisible)
        let bounds = host.bounds
        try #require(bounds.size == size, "drawn at \(bounds.size), not \(size)")
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = bounds.size
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: bounds, to: rep)
        }
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let drawn = NSImageView(image: image)
        drawn.imageScaling = .scaleNone
        return drawn
    }

    // MARK: - Recordings

    @MainActor
    final class Recordings {
        let model: RecordingsModel
        let recorded: RecordingID
        let recording: () -> RecordingModel

        init(model: RecordingsModel, recorded: RecordingID, recording: @escaping () -> RecordingModel) {
            self.model = model
            self.recorded = recorded
            self.recording = recording
        }
    }

    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 41207, startedAt: Date(timeIntervalSince1970: 1_793_944_800)))

    static func recordings(
        seeded: Bool = true, name: String = "ubuntu", system: GuestOperatingSystem = .linux,
        engine: VirtualMachineEngineKind = .virtualization
    ) async throws -> Recordings {
        let auditStore = FakeAuditStore()
        let store = FakeRecordingStore()
        let source = FakeRecordingSource()
        let files = FakeHostFileSystem()
        let clock = Locked(day(9, 13))
        let now: @Sendable () -> Date = {
            clock.withLock { date in
                date += 0.5
                return date
            }
        }
        let trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "alex"), now: now)
        let recorder = SessionRecorder(store: store, source: source, audit: trail, now: now)
        let recordedMachine = RecordedMachine(
            id: VirtualMachineID(), name: name, system: system, engine: engine, width: 1280, height: 800,
            setting: .on)
        source.add(recordedMachine)
        await trail.open()
        var recorded = RecordingID()
        if seeded {
            let machine = AuditMachine(id: recordedMachine.id, name: name)
            let screen = Screenshot(
                png: try screenPNG(width: 1280, height: 800), width: 1280, height: 800,
                frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 4))
            let calls: [(String, String, RecordedReply)] = [
                ("screen_capture", "screenshot", .screenshot(screen)), ("vm_info", "info", .ok),
                ("input_actions", "perform", .ok),
            ]
            for (index, call) in calls.enumerated() {
                let ticket = try #require(
                    try await trail.begin(
                        AuditCall(op: call.1, machine: machine), by: claude,
                        tool: AuditToolCall(name: call.0, call: String(index + 1))))
                let seq = try #require(ticket.seq)
                await recorder.willServe(
                    RecordedCall(
                        session: session, actor: claude, machine: machine, seq: seq,
                        tool: AuditToolCall(name: call.0, call: String(index + 1)), op: call.1))
                await recorder.served(seq, call.2)
                await trail.end(ticket, .ok, detail: [:])
            }
            await recorder.sessionEnded(session)
            recorded = try #require(store.ids.first)
            let folder = store.folder(of: recorded, machine: recordedMachine.id)
            for file in store.files(of: recorded) {
                files[file: folder.appending(path: file).path(percentEncoded: false)] = store.data(file, of: recorded)
            }
            seed(store, name: "debian", client: "codex", at: day(11, 2), calls: 42, minutes: 18)
            seed(store, name: "fedora", client: "claude-code", at: day(16, 20, daysBefore: 1), calls: 7, minutes: 4)
            seed(store, name: "ubuntu", client: "claude-code", at: day(14, 12), calls: nil, minutes: nil)
        }
        let audit = AuditReader(store: auditStore, heads: FakeAuditHeads(), snapshot: { await trail.snapshot() })
        let model = RecordingsModel(
            service: RecordingReader(store: store), audit: audit, edition: BetaEdition(), write: { _, _ in [] })
        await model.load()
        let quickLook = URL(filePath: "/tmp/com.osmates.OSMates/Recording Screens", directoryHint: .isDirectory)
        let id = recorded
        return Recordings(model: model, recorded: id) {
            let recording = RecordingModel(
                id: id, recordings: RecordingReader(store: store), audit: audit,
                reader: RecordingFileReader(files: files), files: files, quickLookFolder: quickLook)
            return recording
        }
    }

    // A recording known by its index alone, still recording without `minutes`.
    private static func seed(
        _ store: FakeRecordingStore, name: String, client: String, at date: Date, calls: Int?, minutes: Int?
    ) {
        let machine = RecordedMachine(
            id: VirtualMachineID(), name: name, system: .linux, engine: .virtualization, setting: .on)
        let actor = AuditActor(kind: .agent, session: "500@\(Int(date.timeIntervalSince1970))", client: client)
        var index = (try? RecordingIndexLine.open(at: date, seq: 1, by: actor, machine: machine).line) ?? Data()
        if let minutes {
            index +=
                (try? RecordingIndexLine.close(
                    at: date.addingTimeInterval(TimeInterval(minutes * 60)), reason: .sessionEnded, calls: calls ?? 0,
                    files: 3, bytes: 18 << 20
                ).line) ?? Data()
        }
        store.seed(RecordingID(), machine: machine.id, files: [RecordingFiles.index: index])
    }

    // The app decodes a recording's screen with PNGScreen, which only the app links.
    nonisolated static func image(_ data: Data, width: Int, height: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == width, image.height == height
        else { return nil }
        return image
    }

    // A desktop with a window and a few lines, drawn here.
    static func screenPNG(width: Int, height: Int) throws -> Data {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { rect in
            NSColor(srgbRed: 0.18, green: 0.32, blue: 0.46, alpha: 1).setFill()
            rect.fill()
            let window = NSRect(x: 160, y: 120, width: 960, height: 560)
            NSColor(white: 0.96, alpha: 1).setFill()
            window.fill()
            NSColor(white: 0.82, alpha: 1).setFill()
            NSRect(x: window.minX, y: window.minY, width: window.width, height: 36).fill()
            NSColor(white: 0.2, alpha: 1).setFill()
            for line in 0..<8 {
                NSRect(
                    x: window.minX + 32, y: window.minY + 72 + CGFloat(line * 36), width: CGFloat(520 - line * 30),
                    height: 14
                ).fill()
            }
            return true
        }
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}
