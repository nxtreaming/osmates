import Foundation
import OSMatesDomain
import Testing

// What a record keeps of a request: names, counts, bytes and digests, never a secret (ADR-0098 point 3).
@Suite struct AuditDetailTests {
    static let secrets = [
        "pw-7f3a", "TOKEN=k-91", "typed-55", "paste-62", "s3-c", "v-12", "in-77", "chunk-31", "clip-84",
    ]

    // Each record as the trail writes it.
    func lines(_ details: [[String: AuditValue]]) throws -> String {
        try details.enumerated().map { index, detail in
            let record = AuditRecord(
                seq: UInt64(index + 1), time: "2026-10-28T07:03:12.345Z", type: .call, op: "x", detail: detail,
                prev: AuditLine.genesis)
            return String(decoding: try AuditLine.encode(record).line, as: UTF8.self)
        }.joined()
    }

    func expectNoSecret(in text: String) {
        for secret in Self.secrets {
            #expect(!text.contains(secret), "\(secret) in \(text)")
            #expect(!text.contains(AuditDigest.sha256Hex(Data(secret.utf8))), "the SHA-256 of \(secret)")
        }
    }

    @Test func keepsNoSecretTypedTextOrClipboard() throws {
        let userData = try GuestUserData(Data("#cloud-config\nwrite_files: [{content: TOKEN=k-91}]".utf8))
        let creation = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, user: "osmates",
            password: "pw-7f3a", userData: userData)
        let process = GuestProcessRequest(
            ["/usr/bin/tool", "--password=s3-c"], environment: ["API_KEY": "v-12"], takesInput: true)
        let failed = JobStatus(
            id: JobID(), kind: .execute,
            summary: JobRequest.execute(machine: "dev", process: process, input: nil).summary, machine: "dev",
            state: .failed, progress: JobProgress(message: "Running /usr/bin/tool --password=s3-c"),
            failure: ServiceFailure(explanation: Explanation(problem: "tool --password=s3-c failed")),
            output: [.standardOutput: 12])
        let details: [[String: AuditValue]] = [
            AuditDetail.machineRequest(creation),
            AuditDetail.job(.createMachine(creation)),
            AuditDetail.input([.type("typed-55"), .paste("paste-62"), .press(Keystroke(.return))]),
            AuditDetail.exec(process, input: Data("in-77".utf8)),
            AuditDetail.job(.execute(machine: "dev", process: process, input: Data("in-77".utf8))),
            AuditDetail.guest(.startProcess(process, id: "ab12", again: false)),
            AuditDetail.guest(
                .writeFile(GuestFileWrite(path: "/root/x", offset: 0, data: Data("chunk-31".utf8), truncates: true))),
            AuditDetail.guest(.stageClipboard(stage: 1, offset: 0, total: 7, data: Data("clip-84".utf8))),
            AuditDetail.guest(.setClipboard(ClipboardSet(stage: 1, text: ClipboardRange(offset: 0, length: 7)))),
            AuditDetail.guest(
                .writeInput(process: "ab12", data: Data("in-77".utf8), offset: 0, closing: true, wait: .zero)),
            AuditDetail.jobEnd(failed),
        ]
        let text = try lines(details)
        expectNoSecret(in: text)
        #expect(text.contains(#""typedCharacters":8"#) && text.contains(#""pastedCharacters":8"#), "\(text)")
        #expect(text.contains(#""userDataBytes":"#) && text.contains(#""inputBytes":5"#))
        #expect(text.contains(#""env":["API_KEY"]"#) && text.contains(#""argc":2"#))
        #expect(text.contains(#""bytes":8"#) && text.contains(#""stdoutBytes":12"#))
        #expect(!text.contains("failure"))
    }

    // The choices are recorded, the product key only as given (ADR-0115).
    @Test func recordsWindowsChoicesButNeverTheProductKey() throws {
        var request = MachineRequest(
            name: "win", image: "windows", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, password: "pw-7f3a")
        request.windows = WindowsChoices(edition: "education")
        request.locale = LocaleChoices(region: "en-DE", keyboards: ["0000040C"], timeZone: "Europe/Berlin")
        request.productKey = "KEY55-KEY55-KEY55-KEY55-KEY55"
        let text = try lines([AuditDetail.machineRequest(request), AuditDetail.job(.createMachine(request))])
        #expect(!text.contains("KEY55") && !text.contains("pw-7f3a"), "\(text)")
        #expect(text.contains(#""productKey":true"#) && text.contains(#""edition":"education""#), "\(text)")
        #expect(text.contains(#""keyboards":["0000040C"]"#) && text.contains("Berlin"), "\(text)")
        let typed = try lines([AuditDetail.input([.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a, .b])])])])
        #expect(typed.contains(#""typedCharacters":2"#) && typed.contains(#""keystrokes":1"#), "\(typed)")
    }

    // An agent asks for its session; only the person names a process (ADR-0143).
    @Test func recordsABoundClone() {
        let bound = AuditDetail.clone(CloneRequest(source: "dev", name: "copy", boundToSession: true))
        let owned = AuditDetail.clone(CloneRequest(source: "dev", name: "copy", ownerProcess: 501))

        #expect(bound["boundToSession"] == true && bound["ownerProcess"] == nil)
        #expect(owned["ownerProcess"] == 501 && owned["boundToSession"] == nil)
    }

    // ADR-0176: a copy of a macOS machine's identity is in the trail.
    @Test func recordsACloneThatKeepsTheIdentifier() {
        let kept = AuditDetail.clone(CloneRequest(source: "mac", name: "copy", keepsIdentifier: true))
        #expect(kept["keepsIdentifier"] == true)
        #expect(AuditDetail.clone(CloneRequest(source: "mac", name: "copy"))["keepsIdentifier"] == nil)
    }

    // A step forced past a disk that may stall Windows is in the trail (ADR-0053).
    @Test func recordsAForcedCloneAndSnapshot() {
        #expect(AuditDetail.clone(CloneRequest(source: "win", name: "copy", force: true))["force"] == true)
        #expect(AuditDetail.clone(CloneRequest(source: "win", name: "copy"))["force"] == nil)
        let forced = AuditDetail.job(.snapshot(machine: "win", name: nil, includingMemory: false, force: true))
        #expect(forced == ["memory": false, "force": true])
        #expect(AuditDetail.job(.snapshot(machine: "win", name: nil, includingMemory: false))["force"] == nil)
    }

    @Test func recordsAProgramByPathAndArgumentCount() {
        let detail = AuditDetail.exec(
            GuestProcessRequest(
                ["/bin/echo", "audit-x", "y"], environment: ["B": "2", "A": "1"], workingDirectory: "/tmp",
                user: "root", timeout: .seconds(30), runsOnDesktop: true, architecture: .x64))
        #expect(detail["program"] == "/bin/echo")
        #expect(detail["argc"] == 3)
        #expect(detail["env"] == .array(["A", "B"]))
        #expect(detail["cwd"] == "/tmp" && detail["user"] == "root" && detail["desktop"] == true)
        #expect(detail["architecture"] == "x64" && detail["timeout"] == 30)
        #expect(!detail.values.contains("audit-x"))
    }

    @Test func hashesFileCopiesAndScreenshotsOnly() {
        let png = Data("png-bytes".utf8)
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 9)
        let screenshot = AuditDetail.screenshot(Screenshot(png: png, width: 640, height: 480, frame: frame))
        #expect(screenshot["sha256"] == AuditValue(AuditDigest.sha256Hex(png)))
        #expect(screenshot["frame"] == "5e0c9b21-9")
        #expect(screenshot["bytes"] == 9 && screenshot["width"] == 640)
        let copy = TransferResult(
            destination: "/tmp/x", bytes: 3, files: 1, verification: Verification(.verified, "same"), sha256: "abc")
        let ended = AuditDetail.jobEnd(
            JobStatus(
                id: JobID(), kind: .transfer, summary: "", machine: "dev", state: .succeeded, result: .transfer(copy)))
        #expect(ended["sha256"] == "abc" && ended["bytes"] == 3 && ended["verification"] == "verified")
        let chunk = AuditDetail.guest(.readFile(path: "/etc/shadow", offset: 0, length: 4096))
        #expect(chunk["sha256"] == nil && chunk["bytes"] == 4096)
    }

    // A read of the login screen's focus keeps its wait (ADR-0145).
    @Test func recordsALoginFocusRead() {
        #expect(AuditDetail.guestOp(.loginFocus(wait: .seconds(3))) == "loginFocus")
        #expect(AuditDetail.guest(.loginFocus(wait: .milliseconds(2500))) == ["waitMs": 2500])
    }

    // A machine's network change names the network it moves to (ADR-0098 point 2).
    @Test func recordsANetworkChange() {
        #expect(AuditDetail.settingChange(.network(.shared(name: "lab"))) == ["network": "shared:lab"])
        #expect(AuditDetail.settingChange(.network(.nat)) == ["network": "nat"])
        #expect(AuditDetail.settingChange(.network(.hostOnly(name: "lab"))) == ["network": "host-only:lab"])
        #expect(
            AuditDetail.settingChange(.network(.hostOnly(name: "lab"), address: IPv4Address(0xC0A8_460A)))
                == ["network": "host-only:lab", "address": "192.168.70.10"])
    }

    @Test func recordsAProcessorRename() {
        #expect(AuditDetail.settingChange(.processorName("Lab CPU")) == ["processorName": "Lab CPU"])
    }

    // A recording's setting by its name, and its records with the index's SHA-256 and why (ADR-0101 point 3).
    @Test func namesTheRecordingSetting() {
        #expect(AuditDetail.settingChange(.recording(.on)) == ["recording": "on"])
        #expect(AuditDetail.settingChange(.mute(true)) == ["mute": true])
        #expect(AuditDetail.settingChange(.microphone(false)) == ["microphone": false])
        let id = RecordingID()
        let machine = AuditMachine(id: VirtualMachineID(), name: "dev")
        let closed = RecordingNote.closed(
            id, machine: machine, reason: .sessionEnded, calls: 4, files: 3, bytes: 900, sha256: "ab")
        #expect(closed.op == "recordingClosed" && closed.machine == machine)
        #expect(
            AuditDetail.recording(closed) == [
                "recording": AuditValue(id.description), "reason": "sessionEnded", "calls": 4, "files": 3,
                "bytes": 900, "sha256": "ab",
            ])
        let left = RecordingNote.closed(
            id, machine: machine, reason: .leftOpen, calls: nil, files: 1, bytes: 10, sha256: "cd")
        #expect(AuditDetail.recording(left)["calls"] == nil)
        #expect(
            AuditDetail.recording(.opened(id, machine: machine, session: "500@1", setting: .on)) == [
                "recording": AuditValue(id.description), "session": "500@1", "setting": "on",
            ])
        #expect(AuditDetail.recording(.removed(id, machine: machine, reason: "age"))["reason"] == "age")
    }

    @Test func capsArraysAt64() {
        let list = AuditValue.texts((0..<100).map(String.init))
        guard case .array(let values) = list else {
            Issue.record("\(list)")
            return
        }
        #expect(values.count == 65)
        #expect(values.last == .object(["more": 36]))
        #expect(AuditValue(String(repeating: "x", count: 5000)).string?.utf8.count ?? 0 <= AuditValue.maximumBytes)
        #expect(AuditValue(String(repeating: "x", count: 5000)).string?.hasSuffix("…") == true)
    }

    // A basic display start and a forced driver set are in a start's detail, and only when asked (ADR-0114).
    @Test func recordsAStartsBasicDisplayAndDrivers() {
        let options = StartOptions(withoutNetwork: true, basicDisplay: true, installsDrivers: true)
        #expect(
            AuditDetail.start(options) == [
                "window": true, "network": false, "basicDisplay": true, "installsDrivers": true,
            ])
        #expect(AuditDetail.start(StartOptions()) == ["window": true, "network": true])
        #expect(
            AuditDetail.start(StartOptions(inRecovery: true)) == ["window": true, "network": true, "inRecovery": true])
        #expect(
            AuditDetail.job(.startMachine(name: "dev", readiness: .agent, options: options))
                == AuditDetail.start(options).merging(["readiness": "agent"]) { _, new in new })
    }

    @Test func buildsJobEndsWithoutSummaryOrProgress() {
        let run = RunResult(
            clone: "dev-run-1", machine: VirtualMachineID(), exit: GuestProcessState(isRunning: false, exitCode: 0),
            copiedOut: [])
        let status = JobStatus(
            id: JobID(), kind: .run, summary: "Run secret-summary in a clone of dev", machine: "dev",
            state: .succeeded, progress: JobProgress(message: "secret-progress"), result: .run(run),
            output: [.standardOutput: 7, .standardError: 2])
        let detail = AuditDetail.jobEnd(status)
        #expect(detail["clone"] == "dev-run-1" && detail["exitCode"] == 0)
        #expect(detail["stdoutBytes"] == 7 && detail["stderrBytes"] == 2)
        #expect(detail["kind"] == "run" && detail["state"] == "succeeded")
        #expect(!"\(detail)".contains("secret-summary") && !"\(detail)".contains("secret-progress"))
        let failed = JobStatus(
            id: JobID(), kind: .snapshot, summary: "", machine: "dev", state: .failed,
            failure: ServiceFailure(explanation: Explanation(problem: "The volume is full.")))
        #expect(AuditDetail.jobEnd(failed)["failure"] == "The volume is full.")
    }

    // ADR-0104: the case of a job's failure for every kind; its text only where the request carries no secret.
    @Test func keepsAJobsFailureCodeForEveryKind() {
        let explanation = Explanation(
            code: "networkUnavailable", problem: "The network could not start: tool --password=s3-c.")
        for kind in [JobKind.execute, .run, .createMachine, .startMachine] {
            let failed = JobStatus(
                id: JobID(), kind: kind, summary: "", machine: "dev", state: .failed,
                failure: ServiceFailure(explanation: explanation))
            let detail = AuditDetail.jobEnd(failed)
            #expect(detail["failureCode"] == "networkUnavailable", "\(kind)")
            #expect((detail["failure"] != nil) == (kind == .startMachine), "\(kind)")
        }
    }

    @Test func describesEachRecordInOneLine() {
        let record = AuditRecord(
            seq: 12, time: "2026-10-28T07:03:12.345Z", type: .call,
            by: AuditActor(kind: .agent, session: "500@1790000000", client: "claude", clientKind: "team"),
            machine: AuditMachine(name: "dev"), tool: AuditToolCall(name: "vm_exec", call: "7"), op: "exec",
            detail: ["program": "/bin/echo", "argc": 2], outcome: .ok, prev: AuditLine.genesis)
        let line = record.description
        #expect(!line.contains("\n"))
        #expect(
            line
                == "2026-10-28T07:03:12.345Z #12 call agent “claude” (500@1790000000) vm_exec#7 dev exec ok "
                + "argc=2 program=/bin/echo", "\(line)")
    }
}

// How long the trail keeps a file, and when osmatesd logs its head (ADR-0098 points 8 and 9).
@Suite struct AuditRetentionTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let day: TimeInterval = 86_400

    func file(_ first: UInt64, daysAgo: Double, size: UInt64 = 1 << 20) -> AuditFileSummary {
        AuditFileSummary(
            name: AuditFile.name(first: first, at: Self.now), size: size, first: first, last: first + 9,
            lastTime: Self.now.addingTimeInterval(-daysAgo * Self.day))
    }

    @Test func dropsFilesOlderThan90Days() {
        let files = [file(1, daysAgo: 120), file(11, daysAgo: 91), file(21, daysAgo: 89), file(31, daysAgo: 0)]
        let expired = AuditRetention().expired(files, current: files[3].name, now: Self.now)
        #expect(expired.map(\.file) == [files[0].name, files[1].name])
        #expect(expired.allSatisfy { $0.reason == "older than 90 days" })
    }

    @Test func dropsOldFilesPast1GiBButNotTheLast14Days() {
        let big: UInt64 = 300 << 20
        let files = [
            file(1, daysAgo: 30, size: big), file(11, daysAgo: 20, size: big), file(21, daysAgo: 13, size: big),
            file(31, daysAgo: 1, size: big), file(41, daysAgo: 0, size: big),
        ]
        let expired = AuditRetention().expired(files, current: files[4].name, now: Self.now)
        #expect(expired.map(\.file) == [files[0].name, files[1].name])
        #expect(expired.allSatisfy { $0.reason.contains("1 GiB") })
        let flood = (0..<10).map { file(UInt64($0 * 10 + 1), daysAgo: 1, size: big) }
        #expect(AuditRetention().expired(flood, current: flood[9].name, now: Self.now).isEmpty)
    }

    // A file with no record, such as one a crash left empty, ages from its last change.
    @Test func agesAFileWithoutRecordsByItsLastChange() {
        let empty = AuditFileSummary(
            name: AuditFile.name(first: 1, at: Self.now), size: 0, modified: Self.now.addingTimeInterval(-91 * Self.day)
        )
        let current = file(2, daysAgo: 0)
        let expired = AuditRetention().expired([empty, current], current: current.name, now: Self.now)
        #expect(expired.map(\.file) == [empty.name])
        let recent = AuditFileSummary(name: empty.name, size: 0, modified: Self.now.addingTimeInterval(-Self.day))
        #expect(AuditRetention().expired([recent, current], current: current.name, now: Self.now).isEmpty)
    }

    @Test func neverDropsTheCurrentFile() {
        let files = [file(1, daysAgo: 200, size: 2 << 30)]
        #expect(AuditRetention().expired(files, current: files[0].name, now: Self.now).isEmpty)
    }

    @Test func asksForAHeadAtMostOnceAMinuteOrEvery1000Records() {
        let retention = AuditRetention()
        #expect(!retention.headDue(sinceHead: 0, lastHead: Self.now.addingTimeInterval(-600), now: Self.now))
        #expect(!retention.headDue(sinceHead: 5, lastHead: Self.now.addingTimeInterval(-59), now: Self.now))
        #expect(retention.headDue(sinceHead: 5, lastHead: Self.now.addingTimeInterval(-60), now: Self.now))
        #expect(retention.headDue(sinceHead: 1000, lastHead: Self.now, now: Self.now))
        #expect(!retention.headDue(sinceHead: 999, lastHead: Self.now, now: Self.now))
    }

    @Test func endsAFileAtTheUTCDayAndPast64MiB() {
        let retention = AuditRetention()
        let started = Date(timeIntervalSince1970: 1_790_035_200 - 10)
        #expect(!retention.rotates(file: started, size: 10, now: started.addingTimeInterval(5)))
        #expect(retention.rotates(file: started, size: 10, now: started.addingTimeInterval(11)))
        #expect(retention.rotates(file: started, size: 64 << 20, now: started))
    }

    @Test func recordsStartsAtLogin() {
        #expect(AuditDetail.settingChange(.startsAtLogin(true)) == ["startsAtLogin": true])
        #expect(AuditDetail.settingChange(.startsAtLogin(false)) == ["startsAtLogin": false])
    }

    @Test func recordsRosetta() {
        #expect(AuditDetail.settingChange(.rosetta(true)) == ["rosetta": true])
        #expect(AuditDetail.settingChange(.rosetta(false)) == ["rosetta": false])
    }

    @Test func recordsKeepsMacAwake() {
        #expect(AuditDetail.settingChange(.keepsMacAwake(true)) == ["keepsMacAwake": true])
        #expect(AuditDetail.settingChange(.keepsMacAwake(false)) == ["keepsMacAwake": false])
    }

    @Test func recordsAcceleration() {
        #expect(AuditDetail.settingChange(.acceleratedGraphics(true)) == ["acceleratedGraphics": true])
        #expect(AuditDetail.settingChange(.acceleratedGraphics(false)) == ["acceleratedGraphics": false])
    }
}
