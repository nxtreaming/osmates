import Foundation
import OSMatesDomain

// The program behind an `osmates` process: the nearest ancestor that is neither part of macOS nor a login shell, such
// as the agent that launched it through a shell (ADR-0077 point 2, ADR-0143).
public struct ClientLocator: Sendable {
    static let maximumHops = 8

    let processes: any ProcessMonitor
    let identities: any CodeIdentityReader
    // The shells(5) a client may run its commands through, as listed and as resolved at each walk.
    let loginShells: @Sendable () -> Set<String>

    public init(
        processes: any ProcessMonitor, identities: any CodeIdentityReader,
        loginShells: @escaping @Sendable () -> Set<String> = { [] }
    ) {
        self.processes = processes
        self.identities = identities
        self.loginShells = loginShells
    }

    // A process that changed while it was read, launchd, or a walk longer than `maximumHops` leaves the client
    // unidentified, known only by the session, and without a process.
    public func locate(from session: MachineOwner, reportedName: String? = nil)
        -> (client: AgentClient, process: MachineOwner?)
    {
        var current = session
        let shells = loginShells()
        for _ in 0..<Self.maximumHops {
            guard let parent = processes.parent(of: current), parent.processIdentifier > 1,
                let signature = identities.signature(of: parent),
                processes.owner(parent.processIdentifier) == parent
            else { break }
            if signature.isPlatform || shells.contains(signature.executable) {
                current = parent
                continue
            }
            return (AgentClient(signature: signature, reportedName: reportedName), parent)
        }
        return (.unidentified(session: session, reportedName: reportedName), nil)
    }

    // The client alone, as the trail names the person's commands.
    public func client(of session: MachineOwner, reportedName: String?) -> AgentClient {
        locate(from: session, reportedName: reportedName).client
    }
}
