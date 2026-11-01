import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesTesting
import Testing

// Each type with hand-written Codable: its placeholder is a value of its own Codable, and what it encodes meets the
// schema it describes, in both forms (ADR-0130 point 4).
@Suite struct DomainSchemasTests {
    static func encoder(_ context: SchemaContext) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if context == .agents {
            encoder.userInfo[GuestMarkup.encodingKey] = true
        }
        return encoder
    }

    static func check<T: SchemaDescribed & Codable & Equatable>(_ samples: [T]) throws {
        let placeholder = T.schemaPlaceholder
        #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(placeholder)) == placeholder, "\(T.self)")
        for context in [SchemaContext.commandLine, .agents] {
            let validator = try SchemaValidator(try TypeSchema.document(for: T.self, context: context))
            for sample in [placeholder] + samples {
                let violations = try validator.violations(of: encoder(context).encode(sample), mode: .strict)
                #expect(violations.isEmpty, "\(T.self) in \(context): \(violations)")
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
    }

    @Test func addresses() throws {
        try Self.check([try #require(IPv4Address("192.168.64.2"))])
        try Self.check([try #require(IPv6Address("fe80::1"))])
        try Self.check([try #require(IPv4Subnet("192.168.64.0/24"))])
        try Self.check([MACAddress.randomLocallyAdministered()])
        try Self.check([ForwardTarget.localhost, try #require(ForwardTarget("127.0.0.53"))])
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
