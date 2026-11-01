import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesMCP
import Testing

// Every path GuestFields marks reaches a string, or HostText as agents read it, in its type's schema, so the schema
// says where `{"guest_data": ...}` stands (ADR-0102, ADR-0130).
@Suite struct GuestFieldsSchemaTests {
    static func fields(_ name: String) -> (type: any Decodable.Type, paths: [GuestPath]) {
        switch name {
        case "machineInfo": (MachineInfo.self, GuestFields.machineInfo)
        case "event": (VirtualMachineEvent.self, GuestFields.event)
        case "guestInfo": (GuestInfo.self, GuestFields.guestInfo)
        case "readiness": (GuestReadiness.self, GuestFields.readiness)
        case "configuration": (MachineConfiguration.self, GuestFields.configuration)
        default: (SnapshotRecord.self, GuestFields.snapshot + GuestFields.guestSnapshot)
        }
    }

    @Test(arguments: ["machineInfo", "event", "guestInfo", "readiness", "configuration", "snapshot"])
    func everyPathReachesAString(_ name: String) throws {
        let (type, paths) = Self.fields(name)
        let types = TypeSchema(context: .agents)
        let schema = try types.schema(for: type)
        for path in paths {
            #expect(throws: Never.self, "\(path)") {
                try ToolOutputs.marking(schema, at: [path], in: types.definitions)
            }
        }
        let marked = try ToolOutputs.marking(schema, at: paths, in: types.definitions)
        let text = String(decoding: try JSONEncoder().encode(marked), as: UTF8.self)
        #expect(text.contains(GuestMarkup.key))
    }

    @Test func aPathToNoStringIsRefused() throws {
        let types = TypeSchema(context: .agents)
        let schema = try types.schema(for: MachineInfo.self)
        for path: GuestPath in ["status", "status.nothing", "configuration.cpuCount"] {
            #expect(throws: ToolOutputs.Failure.self, "\(path)") {
                try ToolOutputs.marking(schema, at: [path], in: types.definitions)
            }
        }
    }
}
