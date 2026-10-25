import Foundation
import OSMatesDomain

// The program behind an `osmates mcp` process: the nearest ancestor that is not part of macOS, such as the agent that
// launched it through a shell (ADR-0077 point 2).
public struct ClientLocator: Sendable {
    static let maximumHops = 8

    let processes: any ProcessMonitor
    let identities: any CodeIdentityReader

    public init(processes: any ProcessMonitor, identities: any CodeIdentityReader) {
        self.processes = processes
        self.identities = identities
    }

    // A process that changed while it was read, launchd, or a walk longer than `maximumHops` leaves the client
    // unidentified, known only by its session.
    public func client(of session: MachineOwner, reportedName: String?) -> AgentClient {
        var current = session
        for _ in 0..<Self.maximumHops {
            guard let parent = processes.parent(of: current), parent.processIdentifier > 1,
                let signature = identities.signature(of: parent),
                processes.owner(parent.processIdentifier) == parent
            else { break }
            if signature.isPlatform {
                current = parent
                continue
            }
            return AgentClient(signature: signature, reportedName: reportedName)
        }
        return .unidentified(session: session, reportedName: reportedName)
    }
}
