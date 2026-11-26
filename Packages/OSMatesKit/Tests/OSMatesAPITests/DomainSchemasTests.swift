import Foundation
import OSMatesAPI
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// Each type with hand-written Codable: its placeholder is a value of its own Codable, and what it encodes meets the
// schema it describes, with the guest's words escaped or marked (ADR-0130 point 4, ADR-0169).
@Suite struct DomainSchemasTests {
    static func encoder(_ form: HostText.Form) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.userInfo[HostText.formKey] = form
        encoder.userInfo[Explanation.formKey] = CommandLineRecovery.Form()
        return encoder
    }

    static func check<T: SchemaDescribed & Codable & Equatable>(_ samples: [T]) throws {
        let placeholder = T.schemaPlaceholder
        #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(placeholder)) == placeholder, "\(T.self)")
        let validator = try SchemaValidator(try TypeSchema.document(for: T.self, context: .commandLine))
        for form in [HostText.Form.escaped, .marked] {
            for sample in [placeholder] + samples {
                let violations = try validator.violations(of: encoder(form).encode(sample), mode: .strict)
                #expect(violations.isEmpty, "\(T.self) \(form): \(violations)")
            }
        }
    }

    @Test func hostText() throws {
        try Self.check(["Started \(guest: "dev\u{2028}x") at \(host: "noon")." as HostText, HostText(host: "a")])
    }

    @Test func identifiers() throws {
        try Self.check([JobID()])
        try Self.check([ApprovalID()])
        try Self.check([RecordingID()])
        try Self.check([FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)])
        try Self.check([try GuestAgentBuild(String(repeating: "ab", count: 32))])
        try Self.check([FakeAccountService.thisMac.id, FakeAccountService.otherMac.id])
        try Self.check([try #require(FakeAccountService.accountID)])
    }

    // What the account's commands will print meets the schema its types describe.
    @Test func accountValues() throws {
        let status = try SchemaValidator(try TypeSchema.document(for: AccountStatus.self, context: .commandLine))
        var problem = FakeAccountService.signedIn
        problem.problem = .unreachable(since: Date(timeIntervalSince1970: 1_800_000_000))
        problem.teams = ["Acme"]
        for sample in [FakeAccountService.signedIn, FakeAccountService.signedOut, .notInThisBuild, problem] {
            let violations = try status.violations(of: Self.encoder(.escaped).encode(sample), mode: .strict)
            #expect(violations.isEmpty, "\(violations)")
        }
        let outcome = try SchemaValidator(
            try TypeSchema.document(for: AccountDeviceCodeOutcome.self, context: .commandLine))
        for sample in [
            AccountDeviceCodeOutcome.waiting, .signedIn(FakeAccountService.signedIn), .failed(.refused(code: "x")),
            .failed(.denied),
        ] {
            let violations = try outcome.violations(of: Self.encoder(.escaped).encode(sample), mode: .strict)
            #expect(violations.isEmpty, "\(violations)")
        }
        let macs = try SchemaValidator(try TypeSchema.document(for: [AccountMac].self, context: .commandLine))
        let listed = try Self.encoder(.escaped).encode([FakeAccountService.thisMac, FakeAccountService.otherMac])
        #expect(try macs.violations(of: listed, mode: .strict).isEmpty)
    }

    @Test func addresses() throws {
        try Self.check([try #require(IPv4Address("192.168.64.2"))])
        try Self.check([try #require(IPv6Address("fe80::1"))])
        try Self.check([try #require(IPv4Subnet("192.168.64.0/24"))])
        try Self.check([MACAddress.randomLocallyAdministered()])
        try Self.check([ForwardTarget.localhost, try #require(ForwardTarget("127.0.0.53"))])
    }

    @Test func egressRules() throws {
        try Self.check([try EgressRule("tcp host:8080"), try EgressRule("[2001:db8::/32]:443")])
    }

    static let machine = VirtualMachineID()

    static var egressRecords: [EgressRecord] {
        let machine = Self.machine
        var connection = EgressRecord.connection(
            transport: "tcp", source: "192.168.64.2:51000", address: "93.184.215.14", port: 443,
            name: HostileGuest.hostile, nameSource: .serverName, decision: .refused, reason: .nameMismatch,
            machine: machine)
        connection.count = 3
        var end = EgressRecord(time: .now, machine: machine, seq: 9, type: .end)
        end.transport = "tcp"
        end.address = "93.184.215.14"
        end.port = 443
        end.bytesOut = 512
        end.bytesIn = 1 << 20
        end.duration = .milliseconds(840)
        var suppressed = EgressRecord(time: .now, machine: machine, type: .suppressed)
        suppressed.suppressed = 120
        return [
            .dns(
                "example.com", type: "A", decision: .allowed, reason: .rule, answers: ["93.184.215.14"], ttl: 300,
                rule: "example.com", machine: machine),
            .dns("10.0.0.1.nip.io", type: "A", decision: .refused, reason: .rebinding, machine: machine),
            connection, end,
            .policy(
                EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")]), path: .filtered,
                machine: machine),
            .policy(.blocked, path: nil, machine: machine), suppressed,
        ]
    }

    // The egress log's lines as the filter writes them meet the schema the reference publishes for the file.
    @Test func egressRecords() throws {
        try Self.check(Self.egressRecords)
        let validator = try SchemaValidator(try APIDocument.File.egressLog(in: .commandLine).schema)
        for record in Self.egressRecords {
            let violations = try validator.violations(of: try record.line(), mode: .strict)
            #expect(violations.isEmpty, "\(record.type): \(violations)")
        }
    }

    @Test func egressStatus() throws {
        let samples = [
            EgressStatus(policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true, sharedNetwork: "lab"),
            EgressStatus(
                policy: EgressPolicy(mode: .allowlist, rules: [try EgressRule("tcp host:8080")]), path: .filtered,
                run: .filtered, restartNeeded: false, pathFollowsPolicy: true, allowed: 4, refused: 2,
                lastRefusal: EgressBlock(
                    destination: HostileGuest.hostile, port: 443, transport: .tcp, reason: .noRule),
                applied: .live),
            EgressStatus(policy: .blocked, path: .direct, run: .detached, applied: .detached),
        ]
        let validator = try SchemaValidator(try TypeSchema.document(for: EgressStatus.self, context: .commandLine))
        for form in [HostText.Form.escaped, .marked] {
            for sample in samples {
                let violations = try validator.violations(of: Self.encoder(form).encode(sample), mode: .strict)
                #expect(violations.isEmpty, "\(form): \(violations)")
            }
        }
    }

    @Test func auditValues() throws {
        try Self.check([
            AuditValue.object(["n": .integer(3), "flag": .bool(true), "list": .array([.string("x")])])
        ])
        try Self.check([try #require(AuditToolCall(name: "vm_exec", call: "42"))])
    }

    // The bytes `audit show --json` prints are what AuditLine wrote, which meet the schema AuditTrailLine declares.
    @Test func trailLines() throws {
        let validator = try SchemaValidator(try TypeSchema.document(for: AuditTrailLine.self, context: .commandLine))
        let records = [
            AuditRecord(
                seq: 1, time: "2026-10-28T07:03:12.345Z", type: .call,
                by: AuditActor(kind: .agent, session: "41@1761634992", client: HostileGuest.hostile),
                machine: AuditMachine(id: VirtualMachineID(), name: "dev"),
                tool: try #require(AuditToolCall(name: "vm_exec", call: "42")), op: "run",
                detail: [
                    "argv": .array([.string(HostileGuest.lineBreaking), .string(HostileGuest.multibyte)]),
                    "options": .object(["n": .integer(3), "flag": .bool(true)]),
                ], outcome: AuditOutcome(.failed, error: "machineNotRunning", text: HostileGuest.hostile), ref: 7,
                job: JobID(), prev: AuditLine.genesis),
            AuditRecord(
                seq: 2, time: "2026-10-28T07:03:13.000Z", type: .event,
                detail: ["output": .string(String(repeating: "x", count: AuditLine.maximum))], prev: AuditLine.genesis),
        ]
        for record in records {
            let (line, hash) = try AuditLine.encode(record)
            let violations = try validator.violations(of: line, mode: .strict)
            #expect(violations.isEmpty, "seq \(record.seq): \(violations)")
            let decoded = try JSONDecoder().decode(AuditTrailLine.self, from: line)
            #expect(decoded.hash == hash && decoded.record.seq == record.seq)
        }
        let cut = try JSONDecoder().decode(AuditTrailLine.self, from: try AuditLine.encode(records[1]).line)
        #expect(cut.record.detail.keys.sorted() == ["truncated"])
    }

    @Test func userDataAndRanges() throws {
        try Self.check([try GuestUserData(content: Data("#!/bin/sh\necho hi\n".utf8))])
        try Self.check([1...64])
        try Self.check([UInt64(1 << 30)...UInt64(1 << 40)])
    }
}
