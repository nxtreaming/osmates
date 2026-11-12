import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A record as one line of the trail, which ends with the hash of the line without it (ADR-0098 point 4).
@Suite struct AuditLineTests {
    static let record = AuditRecord(
        seq: 1, time: "2026-10-28T07:03:12.345Z", type: .call, by: AuditActor(kind: .cli), op: "deleteMachine",
        detail: ["name": "dev"], prev: AuditLine.genesis)

    @Test func endsWithTheHashOfTheLineWithoutIt() throws {
        let (line, hash) = try AuditLine.encode(Self.record)
        let body =
            #"{"by":{"kind":"cli"},"detail":{"name":"dev"},"op":"deleteMachine","prev":"\#(AuditLine.genesis)","#
            + #""seq":1,"time":"2026-10-28T07:03:12.345Z","type":"call"}"#
        #expect(hash == AuditDigest.sha256Hex(Data(body.utf8)))
        #expect(String(decoding: line, as: UTF8.self) == String(body.dropLast()) + #","hash":"\#(hash)"}"# + "\n")
        let text = line.dropLast()
        #expect(String(decoding: text.suffix(AuditLine.tail), as: UTF8.self) == #","hash":"\#(hash)"}"#)
        #expect(AuditDigest.sha256Hex(Data(text.dropLast(AuditLine.tail)) + Data("}".utf8)) == hash)
    }

    @Test func parsesWhatItWrites() throws {
        let (line, hash) = try AuditLine.encode(Self.record)
        let parsed = try AuditLine.parse(line.dropLast()).get()
        #expect(parsed.record == Self.record)
        #expect(parsed.hash == hash)
        #expect(parsed.intact)
    }

    @Test func refusesALineWithoutItsHashMember() throws {
        let (line, _) = try AuditLine.encode(Self.record)
        #expect(throws: AuditLineProblem.incomplete) { try AuditLine.parse(line.prefix(40)).get() }
        let body = try JSONEncoder().encode(Self.record)
        #expect(throws: AuditLineProblem.notARecord(hash: nil)) {
            try AuditLine.parse(body + Data(String(repeating: " ", count: 80).utf8) + Data("}".utf8)).get()
        }
        var changed = Data(line.dropLast())
        let value = try #require(changed.range(of: Data(#""dev""#.utf8))).lowerBound
        changed[value + 1] = UInt8(ascii: "X")
        #expect(try AuditLine.parse(changed).get().intact == false)
    }

    // Escaped before it is hashed, so the stored line is one line to any splitter and still verifies (ADR-0130).
    @Test func aLineSeparatorInANameStaysInItsLine() throws {
        var record = Self.record
        record.machine = AuditMachine(name: HostileGuest.lineBreaking)
        let (line, hash) = try AuditLine.encode(record)
        let text = String(decoding: line, as: UTF8.self)
        #expect(!text.unicodeScalars.contains { $0.value == 0x2028 || $0.value == 0x2029 })
        #expect(text.split(whereSeparator: \.isNewline).count == 1)
        let parsed = try AuditLine.parse(line.dropLast()).get()
        #expect(parsed.intact && parsed.hash == hash)
        #expect(parsed.record == record)
    }

    @Test func escapesAGuestNewlineAndBidiControl() throws {
        var record = Self.record
        record.machine = AuditMachine(name: "a\nb\u{202E}c")
        let (line, _) = try AuditLine.encode(record)
        let text = String(decoding: line, as: UTF8.self)
        #expect(text.contains(#""name":"a\\nb\\u{202e}c""#), "\(text)")
        #expect(line.filter { $0 == 0x0A }.count == 1)
        #expect(try AuditLine.parse(line.dropLast()).get().record.machine?.name == "a\\nb\\u{202e}c")
    }

    // `audit show` prints the app's session, which only its App Intents give (ADR-0180).
    @Test func showsTheAppsSession() {
        var record = Self.record
        record.by = AuditActor(kind: .app, session: AuditOrigin.shortcuts.rawValue)
        #expect(record.description.contains(" app (shortcuts) "), "\(record)")
        record.by = AuditActor(kind: .app)
        #expect(record.description.contains(" app deleteMachine"), "\(record)")
    }

    @Test func cutsADetailPast16KiBInsteadOfThrowing() throws {
        var record = Self.record
        record.detail = Dictionary(
            uniqueKeysWithValues: (0..<40).map { ("key\($0)", AuditValue(String(repeating: "x", count: 1000))) })
        let (line, _) = try AuditLine.encode(record)
        #expect(line.count < AuditLine.maximum)
        let parsed = try AuditLine.parse(line.dropLast()).get()
        #expect(parsed.intact)
        #expect((parsed.record.detail["truncated"]?.integer ?? 0) > Int64(AuditLine.maximum))
        #expect(parsed.record.detail.count == 1)
    }
}

// The MCP tool or method and the JSON-RPC id `osmates mcp` reports, as osmatesd keeps them (ADR-0098 point 13).
@Suite struct AuditToolCallTests {
    @Test func boundsTheNameAndTheCall() {
        #expect(AuditToolCall(name: "vm_exec", call: "12")?.name == "vm_exec")
        #expect(AuditToolCall(name: "resources/read", call: "abc-1")?.call == "abc-1")
        #expect(AuditToolCall(name: String(repeating: "a", count: 65), call: "1") == nil)
        #expect(AuditToolCall(name: "vm_exec", call: String(repeating: "1", count: 65)) == nil)
        #expect(AuditToolCall(name: "vm\u{7}exec", call: "1") == nil)
        #expect(AuditToolCall(name: "vm exec", call: "1") == nil)
        #expect(AuditToolCall(name: "vm_exec", call: "1 2") == nil)
        #expect(AuditToolCall(name: "vm_exec", call: "") == nil)
    }
}

// Who a record names: a command's session, and the client above it when there is one (ADR-0098 point 3).
@Suite struct AuditActorTests {
    // A program in a guest is its account there, escaped and cut, with no session (ADR-0131).
    @Test func aGuestIsEscaped() {
        let caller = GuestCaller(
            account: "ro\u{1B}ot" + String(repeating: "a", count: 300), accountID: "0", processID: 1, image: "sh",
            isAdministrator: true)
        let actor = AuditActor(guest: caller)
        #expect(actor.kind == .guest)
        #expect(actor.client?.contains("\u{1B}") == false)
        #expect((actor.client?.utf8.count ?? 0) <= GuestCaller.maximumBytes)
    }

    @Test func aGuestHasNoSession() {
        let actor = AuditActor(
            guest: GuestCaller(
                account: "500@1790000000", accountID: "0", processID: 1, image: "sh", isAdministrator: true))
        #expect(actor.session == nil && actor.client == "500@1790000000")
    }

    // Remote's helper is its kind alone, in the trail and in `osmates audit show` (ADR-0093 point 4).
    @Test func remotesHelperIsItsKindAlone() throws {
        let record = AuditRecord(
            seq: 7, time: "2026-11-03T07:03:12.345Z", type: .call, by: AuditActor(kind: .remote), op: "status",
            prev: AuditLine.genesis)
        let (line, _) = try AuditLine.encode(record)
        #expect(String(decoding: line, as: UTF8.self).hasPrefix(#"{"by":{"kind":"remote"},"detail":{},"op":"status","#))
        #expect(try AuditLine.parse(line.dropLast()).get().record == record)
        #expect(record.description == "2026-11-03T07:03:12.345Z #7 call remote status")
    }

    @Test func namesACommandsClientButNotTerminal() {
        let process = MachineOwner(processIdentifier: 600, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        let claude = AgentClient(key: "k", kind: .team, name: "claude\u{202E}code", organization: "Anthropic PBC")
        let actor = AuditActor(commandLine: process, client: claude)
        #expect(actor.kind == .cli && actor.session == "600@1790000000")
        #expect(actor.client == "claude\\u{202e}code" && actor.clientKind == "team")
        let typed = AuditActor(commandLine: process, client: .unidentified(session: process, reportedName: nil))
        #expect(typed.client == nil && typed.clientKind == nil && typed.session == "600@1790000000")
    }
}
