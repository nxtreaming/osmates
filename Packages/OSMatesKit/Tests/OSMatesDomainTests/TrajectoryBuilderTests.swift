import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A recording as ATIF v1.6: a step per MCP tool call of its session from the trail, with its screens from the index,
// and system steps for the machine's leases, the person's control and its state (ADR-0101 point 15).
@Suite struct TrajectoryBuilderTests {
    // Records as the trail writes them, a second apart.
    struct Trail {
        static let agent = AuditActor(
            kind: .agent, session: "500@1", client: "claude-code", clientKind: "team", organization: "Anthropic PBC")
        static let machine = AuditMachine(id: TrajectoryBuilderTests.machine.id, name: "dev")

        var records: [AuditRecord] = []
        var seq: UInt64 = 0
        var date = TrajectoryBuilderTests.start

        @discardableResult
        mutating func add(
            _ type: AuditRecordType, by actor: AuditActor? = nil, tool: AuditToolCall? = nil, op: String? = nil,
            detail: [String: AuditValue] = [:], outcome: AuditOutcome? = nil, ref: UInt64? = nil, job: JobID? = nil
        ) -> UInt64 {
            seq += 1
            date.addTimeInterval(1)
            records.append(
                AuditRecord(
                    seq: seq, time: AuditRecord.time(date), type: type, by: actor, machine: Self.machine, tool: tool,
                    op: op, detail: detail, outcome: outcome, ref: ref, job: job, prev: ""))
            return seq
        }

        // A request of a tool call, with its result unless `outcome` is nil.
        @discardableResult
        mutating func call(
            _ tool: String, _ id: String, _ op: String, detail: [String: AuditValue] = [:],
            by actor: AuditActor = agent,
            outcome: AuditOutcome? = .ok
        ) -> UInt64 {
            let call = add(.call, by: actor, tool: AuditToolCall(name: tool, call: id), op: op, detail: detail)
            if let outcome {
                add(.result, outcome: outcome, ref: call)
            }
            return call
        }

        @discardableResult
        mutating func event(_ op: String, _ detail: [String: AuditValue] = [:]) -> UInt64 {
            add(.event, op: op, detail: detail)
        }

        var now: Date { date }
    }

    static let start = Date(timeIntervalSince1970: 1_790_000_000)
    static let machine = RecordedMachine(
        id: VirtualMachineID(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!), name: "dev", system: .linux,
        engine: .virtualization, width: 1280, height: 800, setting: .on)
    static let id = RecordingID("rec-0123456789ab")!

    static func open(seq: UInt64) -> RecordingIndexLine {
        .open(at: start, seq: seq, by: Trail.agent, machine: machine)
    }

    static func screen(
        _ seq: UInt64?, _ cause: RecordingIndexLine.Cause, sha: String, frame: UInt64, after: UInt64? = nil,
        at date: Date = start
    ) -> RecordingIndexLine {
        .screen(
            at: date, seq: seq, cause: cause, after: after,
            screenshot: Screenshot(png: Data(sha.utf8), width: 1280, height: 800, frame: Self.frame(frame)),
            file: "screens/\(sha).png", sha256: sha)
    }

    static func frame(_ number: UInt64) -> FrameID {
        FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: number)
    }

    func build(_ trail: Trail, _ index: [RecordingIndexLine], path: (String) -> String = RecordingFiles.exported)
        -> (document: TrajectoryDocument, problems: [String])
    {
        TrajectoryBuilder.build(Self.id, records: trail.records, index: index, path: path)
    }

    func agentSteps(_ document: TrajectoryDocument) -> [TrajectoryStep] {
        document.steps.filter { $0.source == .agent }
    }

    func images(_ step: TrajectoryStep?) -> [String] {
        (step?.observation?.results ?? []).flatMap(\.content).compactMap(\.source?.path)
    }

    @Test func buildsOneStepPerToolCall() {
        var trail = Trail()
        let first = trail.call("screen_wait", "5", "displayState")
        trail.call("screen_wait", "5", "waitForDisplay")
        trail.call("screen_wait", "5", "screenshot")
        let (document, problems) = build(trail, [Self.open(seq: first)])
        let steps = agentSteps(document)
        #expect(steps.count == 1 && problems.isEmpty)
        #expect(steps.first?.extra?.osmates.requests?.map(\.op) == ["displayState", "waitForDisplay", "screenshot"])
        #expect(steps.first?.toolCalls == [TrajectoryToolCall(toolCallID: "5", functionName: "screen_wait")])
        #expect(document.steps.first?.source == .system && document.steps.first?.stepID == 1)
        #expect(document.steps.map(\.stepID) == Array(1...document.steps.count))
    }

    @Test func ordersStepsByFirstSeq() {
        var trail = Trail()
        let first = trail.call("input_actions", "7", "perform")
        trail.call("vm_info", "8", "info")
        trail.call("input_actions", "7", "perform")
        let steps = agentSteps(build(trail, [Self.open(seq: first)]).document)
        #expect(steps.map { $0.toolCalls?.first?.toolCallID } == ["7", "8"])
        #expect(steps.first?.extra?.osmates.requests?.count == 2)
    }

    @Test func leavesArgumentsEmptyAndKeepsTheTrailsDetailInExtra() throws {
        var trail = Trail()
        let call = trail.call(
            "type_text", "3", "perform", detail: ["actions": .object(["type": 1]), "typedCharacters": 14])
        let document = build(trail, [Self.open(seq: call)]).document
        let step = try #require(agentSteps(document).first)
        #expect(step.toolCalls?.first?.arguments.isEmpty == true && step.message.isEmpty)
        let request = try #require(step.extra?.osmates.requests?.first)
        #expect(request.detail["typedCharacters"] == 14 && request.seq == call && request.outcome == .ok)
        let json = String(decoding: try document.json, as: UTF8.self)
        #expect(json.contains(#""arguments" : {"#) && json.contains(#""typedCharacters" : 14"#))
    }

    @Test func mergesPointerPointsFromTheIndex() throws {
        var trail = Trail()
        let call = trail.call("input_actions", "4", "perform")
        let pointer = [RecordedPointer(action: .click, x: 10, y: 20, button: .left, count: 1)]
        let document = build(
            trail, [Self.open(seq: call), .input(at: Self.start, seq: call, pointer: pointer, more: 2)]
        ).document
        let step = try #require(agentSteps(document).first)
        #expect(step.extra?.osmates.pointer == pointer && step.extra?.osmates.morePointer == 2)
    }

    @Test func attachesAgentAndAfterScreensToTheirStep() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let click = trail.call("input_actions", "2", "perform")
        let document = build(
            trail,
            [
                Self.open(seq: capture), Self.screen(capture, .agent, sha: "aa", frame: 3),
                Self.screen(click, .after, sha: "bb", frame: 5),
            ]
        ).document
        let steps = agentSteps(document)
        #expect(images(steps[0]) == ["images/aa.png"] && images(steps[1]) == ["images/bb.png"])
        #expect(steps[1].extra?.osmates.frames == [Self.frame(5)] && steps[1].extra?.osmates.unchanged == nil)
        #expect(steps[1].observation?.results.first?.sourceCallID == "2")
        #expect(steps[1].observation?.results.first?.content.first == .text("ok"))
    }

    @Test func attachesTheAgentsScreenshotAsTheAfterScreenItStoodFor() {
        var trail = Trail()
        let click = trail.call("input_actions", "2", "perform")
        let capture = trail.call("screen_capture", "3", "screenshot")
        let document = build(
            trail, [Self.open(seq: click), Self.screen(capture, .agent, sha: "cc", frame: 9, after: click)]
        ).document
        let steps = agentSteps(document)
        #expect(images(steps[0]) == ["images/cc.png"] && steps[0].extra?.osmates.unchanged == nil)
        #expect(images(steps[1]) == ["images/cc.png"])
    }

    @Test func attachesTheNewestScreenToAStepThatChangedNothing() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let shift = trail.call("input_actions", "2", "perform")
        let later = trail.call("input_actions", "3", "perform")
        let document = build(
            trail,
            [
                Self.open(seq: capture), Self.screen(capture, .agent, sha: "aa", frame: 3),
                Self.screen(later, .after, sha: "dd", frame: 8),
            ]
        ).document
        let step = agentSteps(document).first { $0.toolCalls?.first?.toolCallID == "2" }
        #expect(images(step) == ["images/aa.png"] && step?.extra?.osmates.unchanged == true)
        #expect(step?.extra?.osmates.requests?.first?.seq == shift)
    }

    @Test func addsSystemStepsForLeasesThePersonsControlAndTheMachinesState() {
        var trail = Trail()
        let type = trail.call("type_text", "1", "perform")
        let started = trail.event("controlStarted", ["holder": "claude-code"])
        let leaseTime = trail.now
        trail.event("controlPaused", ["holder": "claude-code"])
        trail.event("personTookControl")
        let resumed = trail.event("controlResumed", ["holder": "claude-code"])
        let resumeTime = trail.now
        trail.event("controlEnded", ["holder": "claude-code", "reason": "released"])
        trail.event("state", ["state": "stopped"])
        trail.event("deleted")
        trail.event("networkChanged", ["network": "10.0.0.2"])
        let document = build(
            trail,
            [
                Self.open(seq: type), Self.screen(type, .lease, sha: "le", frame: 1, at: leaseTime),
                Self.screen(nil, .resumed, sha: "re", frame: 2, at: resumeTime),
            ]
        ).document
        let system = document.steps.dropFirst().filter { $0.source == .system }
        #expect(
            system.compactMap(\.extra?.osmates.event) == [
                "controlStarted", "controlPaused", "personTookControl", "controlResumed", "controlEnded", "state",
                "deleted",
            ])
        #expect(images(system.first { $0.extra?.osmates.seq == started }) == ["images/le.png"])
        #expect(images(system.first { $0.extra?.osmates.seq == resumed }) == ["images/re.png"])
        #expect(system.contains { $0.message == "dev is stopped." })
    }

    // An unchanged frame takes no lease or resumed screen; the step shows what the agent last saw.
    @Test func showsTheNewestScreenForALeaseOrResumeWithoutItsOwn() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let captureTime = trail.now
        let type = trail.call("type_text", "2", "perform")
        let started = trail.event("controlStarted", ["holder": "claude-code"])
        let typeTime = trail.now.addingTimeInterval(0.5)
        trail.event("controlPaused", ["holder": "claude-code"])
        let resumed = trail.event("controlResumed", ["holder": "claude-code"])
        let document = build(
            trail,
            [
                Self.open(seq: capture), Self.screen(capture, .agent, sha: "aa", frame: 3, at: captureTime),
                Self.screen(type, .after, sha: "bb", frame: 4, at: typeTime),
            ]
        ).document
        let lease = document.steps.first { $0.extra?.osmates.seq == started }
        #expect(images(lease) == ["images/aa.png"] && lease?.extra?.osmates.unchanged == true)
        let resume = document.steps.first { $0.extra?.osmates.seq == resumed }
        #expect(images(resume) == ["images/bb.png"] && resume?.extra?.osmates.unchanged == true)
        let paused = document.steps.first { $0.extra?.osmates.event == "controlPaused" }
        #expect(paused?.observation == nil, "only a lease's start and a resume take a screen")
    }

    @Test func leavesOutAnotherSessionsCalls() {
        var trail = Trail()
        let mine = trail.call("vm_info", "1", "info")
        trail.call("vm_info", "1", "info", by: AuditActor(kind: .agent, session: "600@1", client: "codex"))
        trail.call("vm_info", "2", "info", by: AuditActor(kind: .cli, session: "700@1"))
        let steps = agentSteps(build(trail, [Self.open(seq: mine)]).document)
        #expect(steps.count == 1 && steps.first?.extra?.osmates.requests?.first?.seq == mine)
    }

    @Test func namesACallWithoutItsResult() {
        var trail = Trail()
        let call = trail.call("vm_exec", "6", "exec", outcome: nil)
        let (document, problems) = build(trail, [Self.open(seq: call)])
        #expect(problems == ["Call \(call) (vm_exec #6) has no result in the trail."])
        #expect(document.extra?.osmates.problems == problems)
        #expect(agentSteps(document).first?.observation?.results.first?.content.first == .text("no result"))
    }

    @Test func describesAProgramsEndAndARefusal() {
        var trail = Trail()
        let exec = trail.call("vm_exec", "6", "exec")
        trail.add(
            .job, op: "execute", detail: ["exitCode": 3, "stdoutBytes": 10, "stderrBytes": 4], outcome: .ok, ref: exec,
            job: JobID("job-0123456789ab"))
        trail.call(
            "input_actions", "7", "perform",
            outcome: AuditOutcome(.refused, error: "notPermitted", operation: "perform", reason: "profile observe"))
        let steps = agentSteps(build(trail, [Self.open(seq: exec)]).document)
        #expect(
            steps.map { $0.observation?.results.first?.content.first?.text } == [
                "ok; job job-0123456789ab: ok, exit 3, 14 bytes of output", "refused: perform, profile observe",
            ])
    }

    // A failure's words may be the guest's, so the step marks them as the agent saw them (ADR-0102).
    @Test func marksAFailuresWords() {
        var trail = Trail()
        let read = trail.call(
            "vm_read_file", "8", "readFile", outcome: AuditOutcome(.failed, error: HostileGuest.hostile))
        let steps = agentSteps(build(trail, [Self.open(seq: read)]).document)
        #expect(
            steps.first?.observation?.results.first?.content.first?.text
                == "failed: " + GuestMarkup.inline(HostileGuest.hostile))
    }

    @Test func namesTheVideosThatHaveAFile() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        var machine = Self.machine
        machine.setting = .video
        let none = VideoSummary(bytes: 0, frames: 0, duration: 0, width: 1280, height: 800, end: .closed)
        let index: [RecordingIndexLine] = [
            .open(at: Self.start, seq: capture, by: Trail.agent, machine: machine),
            .video(at: Self.start, file: "video-1.mp4"),
            .videoEnd(at: Self.start, file: "video-1.mp4", end: .machineStopped, summary: nil, bytes: 9, sha256: "01"),
            .video(at: Self.start, file: "video-2.mp4"),
            .videoEnd(at: Self.start, file: "video-2.mp4", end: .closed, summary: none, bytes: nil, sha256: nil),
            .video(at: Self.start, file: "video-3.mp4"),
        ]
        let document = build(trail, index).document
        #expect(document.extra?.osmates.videos == ["video/video-1.mp4", "video/video-3.mp4"])
        #expect(document.steps.first?.message.contains("a video of the display") == true)
        #expect(build(trail, [Self.open(seq: capture)]).document.extra?.osmates.videos == nil)
    }

    // The opening says what the index holds, whatever the setting was when the recording opened.
    @Test func mentionsAVideoOnlyWhenThereIsOne() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let started: [RecordingIndexLine] = [
            Self.open(seq: capture),
            .video(at: Self.start, file: "video-1.mp4"),
            .videoEnd(at: Self.start, file: "video-1.mp4", end: .closed, summary: nil, bytes: 9, sha256: "01"),
        ]
        let opened = build(trail, started).document
        #expect(opened.extra?.osmates.videos == ["video/video-1.mp4"])
        #expect(opened.steps.first?.message.contains("a video of the display") == true, "set to video after it opened")
        var machine = Self.machine
        machine.setting = .video
        let refused: [RecordingIndexLine] = [
            .open(at: Self.start, seq: capture, by: Trail.agent, machine: machine),
            .missed(at: Self.start, seq: nil, what: "video", reason: "no hardware HEVC encoder"),
        ]
        #expect(build(trail, refused).document.steps.first?.message.contains("video") == false)
    }

    // Each step names the lines of egress.jsonl its requests' copies wrote, and the document the file and what the
    // machine's log keeps (ADR-0101 point 17).
    @Test func namesEachStepsEgressLinesAndTheFile() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let exec = trail.call("vm_exec", "2", "exec")
        let late = trail.call("vm_exec", "2", "exec")
        trail.call("input_actions", "3", "perform")
        var machine = Self.machine
        machine.egress = .allowlist
        let index: [RecordingIndexLine] = [
            .open(at: Self.start, seq: capture, by: Trail.agent, machine: machine),
            .egress(at: Self.start, seq: exec, first: 1, lines: 3, bytes: 300, sha256: "01"),
            .egress(at: Self.start, seq: late, first: 4, lines: 1, bytes: 400, sha256: "02"),
            .egress(at: Self.start, seq: nil, first: 5, lines: 2, bytes: 600, sha256: "03"),
        ]
        let document = build(trail, index).document
        let steps = agentSteps(document)
        #expect(steps.map { $0.extra?.osmates.egress } == [nil, [TrajectoryLines(first: 1, last: 4)], nil])
        #expect(document.extra?.osmates.egress == TrajectoryEgress(logging: .traffic, file: "egress.jsonl", lines: 6))
        #expect(document.steps.first?.message.hasSuffix(" 6 lines of dev's egress log are in egress.jsonl.") == true)
    }

    // A recording says what the machine's log keeps, so one without lines is not read as a network that did nothing.
    @Test func saysWhatAMachineWithoutEgressLinesLogs() throws {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        var machine = Self.machine
        func opening(_ machine: RecordedMachine) -> TrajectoryDocument {
            build(trail, [.open(at: Self.start, seq: capture, by: Trail.agent, machine: machine)]).document
        }
        machine.egress = .open
        let nat = opening(machine)
        #expect(nat.extra?.osmates.egress == TrajectoryEgress(logging: .unseen, file: nil, lines: 0))
        #expect(
            nat.steps.first?.message.hasSuffix(
                "output. OSMates saw none of dev's network: Virtualization.framework carried it.") == true,
            "\(nat.steps.first?.message ?? "")")
        machine.engine = .hypervisor
        let engine = opening(machine)
        #expect(engine.extra?.osmates.egress?.logging == .partial)
        #expect(
            engine.steps.first?.message.hasSuffix(
                "dev's network was open, so its egress log keeps only refusals to the Mac's loopback and the "
                    + "credential proxy's requests. dev's egress log got no line.") == true)
        machine.egress = .blocked
        #expect(opening(machine).steps.first?.message.hasSuffix("output. dev's egress log got no line.") == true)
        let message = try #require(build(trail, [Self.open(seq: capture)]).document.steps.first?.message)
        #expect(
            !message.contains("egress") && build(trail, [Self.open(seq: capture)]).document.extra?.osmates.egress == nil
        )
    }

    @Test func mergesAdjacentLines() {
        let ranges = [
            TrajectoryLines(first: 3, last: 5), TrajectoryLines(first: 1, last: 2), TrajectoryLines(first: 9, last: 9),
            TrajectoryLines(first: 4, last: 7),
        ]
        #expect(
            TrajectoryLines.merged(ranges) == [TrajectoryLines(first: 1, last: 7), TrajectoryLines(first: 9, last: 9)])
    }

    @Test func writesAbsolutePathsForShow() {
        var trail = Trail()
        let capture = trail.call("screen_capture", "1", "screenshot")
        let folder = URL(filePath: "/Users/dat/Library/Application Support/OSMates/Recordings/x/rec-0123456789ab")
        let document = build(
            trail, [Self.open(seq: capture), Self.screen(capture, .agent, sha: "aa", frame: 3)],
            path: { folder.appending(path: $0).path(percentEncoded: false) }
        ).document
        #expect(images(agentSteps(document).first) == [folder.path(percentEncoded: false) + "/screens/aa.png"])
    }

    @Test func matchesTheGoldenATIF16Document() throws {
        var trail = Trail()
        trail.add(
            .session, by: Trail.agent, op: "open",
            detail: ["signer": "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)", "reportedName": "claude-code"])
        let capture = trail.call("screen_capture", "1", "screenshot")
        let click = trail.call("input_actions", "2", "perform", detail: ["actions": .object(["click": 1])])
        trail.event("controlStarted", ["holder": "claude-code"])
        let leaseTime = trail.now
        var machine = Self.machine
        machine.egress = .allowlist
        let index: [RecordingIndexLine] = [
            .open(at: Self.start, seq: capture, by: Trail.agent, machine: machine),
            Self.screen(capture, .agent, sha: "aa", frame: 3),
            Self.screen(click, .lease, sha: "le", frame: 3, at: leaseTime),
            .input(
                at: leaseTime, seq: click,
                pointer: [RecordedPointer(action: .click, x: 4, y: 5, button: .left, count: 1)],
                more: 0),
            Self.screen(click, .after, sha: "bb", frame: 6, at: leaseTime),
            .egress(at: leaseTime, seq: click, first: 1, lines: 2, bytes: 410, sha256: "eg"),
        ]
        let json = String(decoding: try build(trail, index).document.json, as: UTF8.self)
        #expect(json == Self.golden, "\(json)")
    }

    static let golden = """
        {
          "agent" : {
            "extra" : {
              "osmates" : {
                "kind" : "team",
                "organization" : "Anthropic PBC",
                "reportedName" : "claude-code",
                "signer" : "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)"
              }
            },
            "name" : "claude-code",
            "version" : "unknown"
          },
          "extra" : {
            "osmates" : {
              "casts" : [

              ],
              "egress" : {
                "file" : "egress.jsonl",
                "lines" : 2,
                "logging" : "traffic"
              },
              "firstSeq" : 1,
              "lastSeq" : 6,
              "machine" : {
                "egress" : "allowlist",
                "engine" : "virtualization",
                "height" : 800,
                "id" : "6F9619FF-8B86-D011-B42D-00C04FC964FF",
                "name" : "dev",
                "setting" : "on",
                "system" : "linux",
                "width" : 1280
              },
              "problems" : [

              ],
              "recording" : "rec-0123456789ab",
              "trees" : [

              ]
            }
          },
          "schema_version" : "ATIF-v1.6",
          "session_id" : "500@1",
          "steps" : [
            {
              "extra" : {
                "osmates" : {
                  "machine" : {
                    "egress" : "allowlist",
                    "engine" : "virtualization",
                    "height" : 800,
                    "id" : "6F9619FF-8B86-D011-B42D-00C04FC964FF",
                    "name" : "dev",
                    "setting" : "on",
                    "system" : "linux",
                    "width" : 1280
                  },
                  "recording" : "rec-0123456789ab"
                }
              },
              "message" : "OSMates recorded claude-code's session 500@1 on dev (linux on virtualization with a 1280 x 800 display): the screens it got and OSMates took while it held the machine, the trees it read and its programs' output. 2 lines of dev's egress log are in egress.jsonl.",
              "source" : "system",
              "step_id" : 1,
              "timestamp" : "2026-09-21T14:13:20.000Z"
            },
            {
              "extra" : {
                "osmates" : {
                  "frames" : [
                    "5e0c9b21-3"
                  ],
                  "requests" : [
                    {
                      "detail" : {

                      },
                      "op" : "screenshot",
                      "outcome" : {
                        "result" : "ok"
                      },
                      "seq" : 2
                    }
                  ]
                }
              },
              "message" : "",
              "observation" : {
                "results" : [
                  {
                    "content" : [
                      {
                        "text" : "ok",
                        "type" : "text"
                      },
                      {
                        "source" : {
                          "media_type" : "image/png",
                          "path" : "images/aa.png"
                        },
                        "type" : "image"
                      }
                    ],
                    "source_call_id" : "1"
                  }
                ]
              },
              "source" : "agent",
              "step_id" : 2,
              "timestamp" : "2026-09-21T14:13:22.000Z",
              "tool_calls" : [
                {
                  "arguments" : {

                  },
                  "function_name" : "screen_capture",
                  "tool_call_id" : "1"
                }
              ]
            },
            {
              "extra" : {
                "osmates" : {
                  "egress" : [
                    {
                      "first" : 1,
                      "last" : 2
                    }
                  ],
                  "frames" : [
                    "5e0c9b21-6"
                  ],
                  "pointer" : [
                    {
                      "action" : "click",
                      "button" : "left",
                      "count" : 1,
                      "x" : 4,
                      "y" : 5
                    }
                  ],
                  "requests" : [
                    {
                      "detail" : {
                        "actions" : {
                          "click" : 1
                        }
                      },
                      "op" : "perform",
                      "outcome" : {
                        "result" : "ok"
                      },
                      "seq" : 4
                    }
                  ]
                }
              },
              "message" : "",
              "observation" : {
                "results" : [
                  {
                    "content" : [
                      {
                        "text" : "ok",
                        "type" : "text"
                      },
                      {
                        "source" : {
                          "media_type" : "image/png",
                          "path" : "images/bb.png"
                        },
                        "type" : "image"
                      }
                    ],
                    "source_call_id" : "2"
                  }
                ]
              },
              "source" : "agent",
              "step_id" : 3,
              "timestamp" : "2026-09-21T14:13:24.000Z",
              "tool_calls" : [
                {
                  "arguments" : {

                  },
                  "function_name" : "input_actions",
                  "tool_call_id" : "2"
                }
              ]
            },
            {
              "extra" : {
                "osmates" : {
                  "detail" : {
                    "holder" : "claude-code"
                  },
                  "event" : "controlStarted",
                  "seq" : 6
                }
              },
              "message" : "claude-code took dev.",
              "observation" : {
                "results" : [
                  {
                    "content" : [
                      {
                        "source" : {
                          "media_type" : "image/png",
                          "path" : "images/le.png"
                        },
                        "type" : "image"
                      }
                    ]
                  }
                ]
              },
              "source" : "system",
              "step_id" : 4,
              "timestamp" : "2026-09-21T14:13:26.000Z"
            }
          ]
        }

        """
}
