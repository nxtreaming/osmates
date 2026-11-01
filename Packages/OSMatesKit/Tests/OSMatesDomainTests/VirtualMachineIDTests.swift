import Foundation
import OSMatesDomain
import Testing

// A dictionary keyed by machine is an object keyed by its identifier, as `agents list --json` prints it (ADR-0130).
@Suite struct VirtualMachineIDTests {
    @Test func aMapByMachineIsAnObjectByIdentifier() throws {
        let id = VirtualMachineID()
        let names = [id: "dev"]
        let data = try JSONEncoder().encode(names)
        #expect(try JSONSerialization.jsonObject(with: data) as? [String: String] == [id.description: "dev"])
        #expect(try JSONDecoder().decode([VirtualMachineID: String].self, from: data) == names)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([VirtualMachineID: String].self, from: Data(#"{"dev":"x"}"#.utf8))
        }
    }
}
