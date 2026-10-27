import Foundation
import LightweightCodeRequirements
import OSMatesContracts
import Testing

@testable import OSMatesXPC

// ADR-0093 point 11: each end holds the other to OSMates' team and the program's identifier as a requirement of the
// running process, which an update's deletion of the file leaves.
@Suite struct PeerRequirementsTests {
    func encoded(_ identifier: String) throws -> String {
        String(
            decoding: try JSONEncoder().encode(PeerRequirements.requirement(signingIdentifier: identifier)),
            as: UTF8.self)
    }

    @Test func eachProgramIsHeldToItsTeamAndIdentifier() throws {
        for role in PeerRole.allCases {
            let requirement = try encoded(role.signingIdentifier)
            #expect(requirement.contains(role.signingIdentifier))
            #expect(requirement != (try encoded("com.example.other")))
        }
        _ = try PeerRequirements.process(signingIdentifier: DaemonContract.daemonIdentifier)
    }
}
