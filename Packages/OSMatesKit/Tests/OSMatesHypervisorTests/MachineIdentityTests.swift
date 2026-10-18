import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

@Suite struct MachineIdentityTests {
    // A start makes the identity again from the machine's identifier, so a disk's subsystem NQN is the same at every
    // start and in every build, one per disk and per machine, apart from its namespace's UUID (ADR-0057).
    @Test func namesEachDisksSubsystemTheSameAtEveryStart() throws {
        let machine = try #require(VirtualMachineID("6F1C2E7A-3B4D-4E5F-8A9B-0C1D2E3F4A5B"))
        let identity = MachineIdentity(machine: machine)
        #expect(identity.subsystemUUID(ofDisk: 0) == MachineIdentity(machine: machine).subsystemUUID(ofDisk: 0))
        // Version 5 UUIDs of `<identifier>/disk/0/subsystem` and the others, worked out apart from this code.
        #expect(identity.subsystemUUID(ofDisk: 0) == UUID(uuidString: "743277ec-3a3c-54ae-9a55-489e1b12e4e9"))
        #expect(identity.subsystemUUID(ofDisk: 1) == UUID(uuidString: "78ba28e2-03f8-5123-8a7d-2a5edef98974"))
        #expect(identity.namespaceUUID(ofDisk: 0) == UUID(uuidString: "a1ac34ad-20dd-557b-9c0a-cb7560d2c88a"))
        let other = MachineIdentity(machine: VirtualMachineID())
        let uuids = [
            identity.subsystemUUID(ofDisk: 0), identity.subsystemUUID(ofDisk: 1), identity.namespaceUUID(ofDisk: 0),
            other.subsystemUUID(ofDisk: 0),
        ]
        #expect(Set(uuids).count == 4)
    }
}
