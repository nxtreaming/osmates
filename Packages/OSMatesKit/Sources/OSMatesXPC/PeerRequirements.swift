import LightweightCodeRequirements
import XPC

// Each end holds the other to OSMates' team and the program's signing identifier as a requirement of its running
// process, which XPC checks for every message without the code's file, which an update deletes (ADR-0093 point 11).
enum PeerRequirements {
    static func process(signingIdentifier: String) throws -> XPCPeerRequirement {
        .codeRequirement(try requirement(signingIdentifier: signingIdentifier))
    }

    static func requirement(signingIdentifier: String) throws -> ProcessCodeRequirement {
        try ProcessCodeRequirement.allOf {
            TeamIdentifierMatchesCurrentProcess()
            SigningIdentifier(signingIdentifier)
        }
    }
}
