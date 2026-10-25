import Foundation
import OSMatesDomain

// The signatures of the Mac's programs, which name an agent's client (ADR-0077 point 2).
public protocol CodeIdentityReader: Sendable {
    // The running process's code, nil when it cannot be read or the process changed while it was read.
    func signature(of process: MachineOwner) -> CodeSignature?
    // OSMates' own command-line tool, signed by OSMates' team, and still the process it was.
    func isCommandLineTool(_ process: MachineOwner) -> Bool
    // The code a file holds, for `osmates agents allow <path>` before the client's first call.
    func signature(ofExecutable path: String) throws -> CodeSignature
}
