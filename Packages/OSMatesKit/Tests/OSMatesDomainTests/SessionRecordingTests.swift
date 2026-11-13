import Foundation
import OSMatesDomain
import Testing

// A recording's id, its index's lines and how long and how much recordings keep (ADR-0101 points 9 to 11).
@Suite struct RecordingIDTests {
    @Test func formatsAndParses() throws {
        let id = RecordingID()
        #expect(id.description.hasPrefix("rec-") && id.description.count == 16)
        #expect(RecordingID(id.description) == id)
        for text in [
            "rec-0123456789AB", "job-0123456789ab", "rec-0123", "rec-0123456789abc", "rec-0123456789ag",
            "rec-012345678\u{FF19}ab", "rec-012345678\u{FF19}",
        ] {
            #expect(RecordingID(text) == nil, "\(text)")
        }
        let encoded = try JSONEncoder().encode([id])
        #expect(try JSONDecoder().decode([RecordingID].self, from: encoded) == [id])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([RecordingID].self, from: Data(#"["x"]"#.utf8)) }
    }
}

@Suite struct RecordingIndexTests {
    static let date = Date(timeIntervalSince1970: 1_790_000_000.5)
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on)

    @Test func roundTripsEveryLineType() throws {
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 42)
        let screenshot = Screenshot(png: Data([1, 2, 3]), width: 1280, height: 800, frame: frame)
        var lines: [RecordingIndexLine] = [
            .open(
                at: Self.date, seq: 7, by: AuditActor(kind: .agent, session: "500@1", client: "claude-code"),
                machine: Self.machine),
            .screen(
                at: Self.date, seq: 8, cause: .agent, after: 7, screenshot: screenshot, file: "screens/ab.png",
                sha256: "ab"),
            .tree(at: Self.date, seq: 9, file: "trees/9.json", bytes: 12, sha256: "cd"),
            .input(
                at: Self.date, seq: 10, pointer: [RecordedPointer(action: .click, x: 1, y: 2, button: .left, count: 2)],
                more: 3),
            .cast(at: Self.date, seq: 11, job: JobID(), file: "exec/job.cast"),
            .castEnd(
                at: Self.date, seq: 11, job: JobID(), seen: 10, kept: 8, removed: 1, sha256: "ef", end: "exit 3"),
            .video(at: Self.date, file: "video-1.mp4"),
            .videoEnd(
                at: Self.date, file: "video-1.mp4", end: .capped,
                summary: VideoSummary(
                    bytes: 9, frames: 3, dropped: 1, duration: 2.5, width: 1280, height: 800, end: .capped),
                bytes: 9, sha256: "01"),
            .egress(at: Self.date, seq: 11, first: 1, lines: 3, skipped: 1, bytes: 420, sha256: "02"),
            .missed(at: Self.date, seq: 12, what: "screen", reason: "undrawn"),
            .capped(at: Self.date, seq: 13, budget: .output),
            .inputs(
                at: Self.date, file: "inputs-1.jsonl", video: "video-1.mp4", lines: 2, dropped: 1, bytes: 300,
                sha256: "04"),
            .close(at: Self.date, reason: .sessionEnded, calls: 4, files: 3, bytes: 900),
        ]
        #expect(Set(lines.map(\.type)) == Set(RecordingIndexLine.Kind.allCases))
        for line in lines {
            let data = try line.line
            #expect(data.last == 0x0A && !data.dropLast().contains(0x0A))
            #expect(try RecordingIndexLine.parse(data) == line)
        }
        #expect(lines[0].time == "2026-09-21T14:13:20.500Z")
        #expect(lines.last?.closeReason == .sessionEnded && lines[6].closeReason == nil)
        #expect(lines[8].file == RecordingFiles.egress && lines[8].first == 1 && lines[8].lines == 3)
        #expect(RecordingIndexLine.egress(at: Self.date, seq: nil, bytes: 1, sha256: "03").skipped == nil)
        #expect(lines[7].end == "capped" && lines[7].frames == 3 && lines[7].dropped == 1 && lines[7].duration == 2.5)
        #expect(String(decoding: try lines[1].line, as: UTF8.self).contains(#""frame":"5e0c9b21-42""#))
        lines[1].frame = nil
        let text = String(decoding: try lines[1].line, as: UTF8.self)
        #expect(!text.contains("frame") && text.contains(#""file":"screens/ab.png""#), "slashes as they are")
    }

    @Test func namesFilesAsAnExportPutsThem() {
        #expect(RecordingFiles.video(2) == "video-2.mp4")
        #expect(RecordingFiles.exported("video-2.mp4") == "video/video-2.mp4")
        #expect(RecordingFiles.exported("screens/ab.png") == "images/ab.png")
        #expect(RecordingFiles.exported("exec/job.cast") == "casts/job.cast")
        #expect(RecordingFiles.exported("trees/9.json") == "trees/9.json")
        #expect(RecordingFiles.exported(RecordingFiles.index) == RecordingFiles.index)
        #expect(RecordingFiles.exported(RecordingFiles.egress) == "egress.jsonl")
    }

    // The export checks the file against its last copy; a copy that wrote nothing names no file (ADR-0101 point 17).
    @Test func namesTheEgressLogByItsLastCopy() {
        let date = Self.date
        #expect(RecordingFiles.egressLog(in: [.missed(at: date, seq: 2, what: "egress.jsonl", reason: "x")]) == nil)
        let log = RecordingFiles.egressLog(in: [
            .egress(at: date, seq: 2, first: 1, lines: 2, bytes: 200, sha256: "01"),
            .screen(
                at: date, seq: 3, cause: .agent,
                screenshot: Screenshot(
                    png: Data([1]), width: 1, height: 1, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1)),
                file: "screens/ab.png", sha256: "ab"),
            .egress(at: date, seq: 4, first: 3, lines: 1, bytes: 300, sha256: "02"),
        ])
        #expect(log?.file == "egress.jsonl" && log?.sha256 == "02")
    }

    // Allowlist and blocked log every name and flow; open logs some on the engine and none on Virtualization.framework,
    // whose own NAT carries the machine (ADR-0086 decisions 1 and 16).
    @Test func saysWhatAMachinesEgressLogKeeps() throws {
        #expect(EgressLogging(engine: .virtualization, mode: .allowlist) == .traffic)
        #expect(EgressLogging(engine: .hypervisor, mode: .blocked) == .traffic)
        #expect(EgressLogging(engine: .hypervisor, mode: .open) == .partial)
        #expect(EgressLogging(engine: .virtualization, mode: .open) == .unseen)
        var machine = Self.machine
        #expect(machine.egressLogging == nil)
        machine.egress = .open
        #expect(machine.egressLogging == .unseen)
        let line = try RecordingIndexLine.open(
            at: Self.date, seq: 1, by: AuditActor(kind: .agent, session: "500@1"), machine: machine
        ).line
        #expect(String(decoding: line, as: UTF8.self).contains(#""egress":"open""#))
    }

    // The names osmatesd writes, and no other: the index is read as another process may have written it (ADR-0101
    // point 16).
    @Test func isOwnTakesItsForms() {
        let sha256 = String(repeating: "0a", count: 32)
        for file in [
            RecordingFiles.screen(sha256), RecordingFiles.tree(0), RecordingFiles.tree(UInt64.max),
            RecordingFiles.cast(JobID()), RecordingFiles.video(1), RecordingFiles.video(12), RecordingFiles.egress,
        ] {
            #expect(RecordingFiles.isOwn(file), "\(file)")
        }
        for file in [
            "screens/\(sha256.uppercased()).png", "screens/\(sha256.dropLast()).png", "screens/../../outside.png",
            "/screens/\(sha256).png", "images/\(sha256).png", "trees/007.json", "trees/-1.json", "trees/.json",
            "trees/1/../2.json", "exec/job-0123456789AB.cast", "exec/job.cast", "exec/../job-0123456789ab.cast",
            "video-.mp4", "video-1.mp4/..", "video/video-1.mp4", RecordingFiles.index, "", "..", "egress.jsonl/..",
            "exec/egress.jsonl", "Egress.jsonl",
            "exec/job-\u{FF10}123456789ab.cast",
        ] {
            #expect(!RecordingFiles.isOwn(file), "\(file)")
        }
    }

    // The export's files and its trajectory's videos both come from here (ADR-0101 point 13).
    @Test func namesEachVideoThatLeftAFile() {
        let date = Self.date
        let videos = RecordingFiles.videos(in: [
            .video(at: date, file: "video-1.mp4"),
            .videoEnd(at: date, file: "video-1.mp4", end: .osmatesdLost, summary: nil, bytes: nil, sha256: nil),
            .videoEnd(at: date, file: "video-1.mp4", end: .closed, summary: nil, bytes: 9, sha256: "01"),
            .video(at: date, file: "video-2.mp4"),
            .videoEnd(at: date, file: "video-2.mp4", end: .closed, summary: nil, bytes: nil, sha256: nil),
            .video(at: date, file: "video-3.mp4"),
            .video(at: date, file: "video-3.mp4"),
        ])
        #expect(videos.map(\.file) == ["video-1.mp4", "video-3.mp4"])
        #expect(videos.map(\.sha256) == ["01", nil])
    }

    @Test func takesAPerformsPointerButNoKeyOrText() {
        let point = DisplayPoint(x: 5, y: 6)
        let actions: [InputAction] =
            [.type("secret"), .paste("pasted"), .press(Keystroke(.a)), .keyDown(.shift), .keyUp(.shift)]
            + [.move(to: point), .scroll(at: point, deltaX: 0, deltaY: 3, modifiers: [])]
            + [
                .drag(
                    path: [point, DisplayPoint(x: 9, y: 9), DisplayPoint(x: 10, y: 11)], button: .left, modifiers: [])
            ]
            + Array(repeating: .click(at: point, button: .right, count: 1, modifiers: []), count: 70)
        let (pointer, more) = RecordedPointer.taken(from: actions)
        #expect(pointer.count == 64 && more == 9)
        #expect(pointer[0] == RecordedPointer(action: .move, x: 5, y: 6))
        #expect(pointer[1] == RecordedPointer(action: .scroll, x: 5, y: 6, deltaX: 0, deltaY: 3))
        #expect(
            pointer[2] == RecordedPointer(action: .drag, x: 5, y: 6, button: .left, endX: 10, endY: 11, points: 3))
    }
}

@Suite struct RecordingLimitsTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let day: TimeInterval = 24 * 60 * 60
    let limits = RecordingLimits()

    func recording(openedDaysAgo days: Double, bytes: UInt64 = 1 << 20, closed: Bool = true) -> StoredRecording {
        let opened = Self.now.addingTimeInterval(-days * Self.day)
        let open = RecordingIndexLine(type: .open, at: opened)
        let close =
            closed ? RecordingIndexLine.close(at: opened, reason: .sessionEnded, calls: 1, files: 1, bytes: 1) : nil
        return StoredRecording(
            id: RecordingID(), machine: VirtualMachineID(), bytes: bytes, open: open, close: close, modified: opened)
    }

    @Test func removesRecordings14DaysAfterTheyOpened() {
        let old = recording(openedDaysAgo: 14)
        let young = recording(openedDaysAgo: 13.9)
        let expired = limits.expired([young, old], now: Self.now)
        #expect(expired.map(\.id) == [old.id] && expired.map(\.reason) == ["age"])
        // Within the trail's 14 days after its last record (ADR-0098 point 8).
        #expect(limits.age == 14 * Self.day)
    }

    @Test func keepsOpenRecordings() {
        let open = recording(openedDaysAgo: 20, bytes: 20 << 30, closed: false)
        #expect(limits.expired([open], now: Self.now).isEmpty)
    }

    @Test func removesTheOldestClosedPast10GiB() {
        let oldest = recording(openedDaysAgo: 3, bytes: 4 << 30)
        let middle = recording(openedDaysAgo: 2, bytes: 4 << 30)
        let open = recording(openedDaysAgo: 4, bytes: 3 << 30, closed: false)
        let newest = recording(openedDaysAgo: 1, bytes: 1 << 30)
        let expired = limits.expired([newest, open, middle, oldest], now: Self.now)
        #expect(expired.map(\.id) == [oldest.id] && expired.map(\.reason) == ["total"])
        #expect(limits.total == 10 << 30)
    }

    @Test func stopsEachBudgetOnItsOwn() {
        #expect(limits.mayWrite(.screens, spent: (1 << 30) - 10, adding: 20, free: nil) == .capped(.screens))
        #expect(limits.mayWrite(.output, spent: 0, adding: 20, free: nil) == nil, "screens past 1 GiB take output")
        #expect(limits.mayWrite(.output, spent: 512 << 20, adding: 1, free: nil) == .capped(.output))
        #expect(limits.mayWrite(.screens, spent: 0, adding: 1, free: nil) == nil)
        #expect(limits.mayWrite(.video, spent: 1 << 30, adding: 1, free: nil) == .capped(.video))
        #expect(limits.mayWrite(.output, spent: 0, adding: 1, free: nil) == nil, "a spent video budget takes output")
        #expect(limits.video == 1 << 30)
        #expect(limits.mayWrite(.egress, spent: 64 << 20, adding: 1, free: nil) == .capped(.egress))
        #expect(limits.mayWrite(.screens, spent: 0, adding: 1, free: nil) == nil, "a spent egress budget takes screens")
        #expect(limits.egress == 64 << 20)
    }

    @Test func stopsMediaBelowTheRoomAMachineNeeds() {
        #expect(limits.freeRoom == HostRoom.toRun && HostRoom.toRun == 6 << 30)
        #expect(limits.mayWrite(.screens, spent: 0, adding: 100, free: 6 << 30) == .lowRoom(free: 6 << 30))
        #expect(limits.mayWrite(.screens, spent: 0, adding: 100, free: (6 << 30) + 100) == nil)
    }

    @Test func rollsAt24HoursOr10000Calls() {
        let opened = Self.now.addingTimeInterval(-Self.day + 1)
        #expect(!limits.rolls(opened: opened, calls: 9_999, now: Self.now))
        #expect(limits.rolls(opened: opened, calls: 10_000, now: Self.now))
        #expect(limits.rolls(opened: opened.addingTimeInterval(-1), calls: 0, now: Self.now))
    }
}
