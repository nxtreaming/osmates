import Foundation
import OSMatesDomain

// The Domain types under the outputs whose Codable is written by hand (ADR-0130 point 4).

extension HostText: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        switch types.context {
        case .commandLine:
            .array(.oneOf(["host", "guest"].map { .object([$0: .string], required: [$0]) }))
        case .agents:
            .string
        }
    }

    public static var schemaPlaceholder: HostText { HostText() }
}

extension JobID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: JobID { known(JobID("job-000000000000")) }
}

extension ApprovalID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: ApprovalID { known(ApprovalID("apr-000000000000")) }
}

extension RecordingID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: RecordingID { known(RecordingID("rec-000000000000")) }
}

extension FrameID: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: FrameID { FrameID(epoch: DisplayEpoch(rawValue: 0), number: 0) }
}

extension IPv4Address: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string(format: "ipv4") }
    public static var schemaPlaceholder: IPv4Address { IPv4Address(0) }
}

extension IPv6Address: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string(format: "ipv6") }
    public static var schemaPlaceholder: IPv6Address { .loopback }
}

extension IPv4Subnet: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: IPv4Subnet { known(IPv4Subnet("10.0.0.0/8")) }
}

extension MACAddress: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: MACAddress { known(MACAddress(bytes: [2, 0, 0, 0, 0, 0])) }
}

// `localhost` or an address.
extension ForwardTarget: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: ForwardTarget { .localhost }
}

extension GuestAgentBuild: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema { .string }
    public static var schemaPlaceholder: GuestAgentBuild {
        known(try? GuestAgentBuild(String(repeating: "0", count: 64)))
    }
}

extension AuditToolCall: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        .object(["name": .string, "call": .string], required: ["name", "call"])
    }

    public static var schemaPlaceholder: AuditToolCall { known(AuditToolCall(name: "tool", call: "1")) }
}

// Any JSON value but null.
extension AuditValue: SchemaDescribed {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        .anyOf([.boolean, .integer, .string, .array(.ref("AuditValue")), .map(.ref("AuditValue"))])
    }

    public static var schemaPlaceholder: AuditValue { .string("") }
}

func known<Value>(_ value: Value?, file: StaticString = #fileID, line: UInt = #line) -> Value {
    guard let value else { preconditionFailure("a placeholder is a valid value", file: file, line: line) }
    return value
}

// Its content as base64, and whether it came compressed; its kind is read from the content.
extension GuestUserData: SchemaDescribed {
    public static func schema(in types: TypeSchema) throws -> JSONSchema {
        .object(
            ["content": try types.schema(for: Data.self), "wasCompressed": .boolean],
            required: ["content", "wasCompressed"])
    }

    public static var schemaPlaceholder: GuestUserData {
        known(try? GuestUserData(content: Data("#cloud-config\n".utf8)))
    }
}

// Swift encodes a range as its two bounds.
extension ClosedRange: SchemaDescribed where Bound: BinaryInteger & Decodable {
    public static func schema(in types: TypeSchema) -> JSONSchema {
        var schema = JSONSchema.array(Bound.isSigned ? .integer : .unsigned)
        schema.minItems = 2
        schema.maxItems = 2
        return schema
    }

    public static var schemaPlaceholder: ClosedRange<Bound> { 0...0 }
}
