import Foundation
import OSMatesDomain

// What became of the start a creation asked for, as a client reads it once the creation's job ended: the machine's
// status, or why osmatesd did not start it (ADR-0232).
public enum CreationStartReport: Hashable, Sendable {
    case started(VirtualMachineStatus)
    case notStarted(Explanation)

    // Nil for a machine that is stopped with no refusal: its creation asked for no start.
    public static func read(_ machine: VirtualMachineID, in service: any VirtualMachineService) async -> Self? {
        if let status = try? await service.virtualMachines().first(where: { $0.id == machine }),
            status.state != .stopped
        {
            return status.lastFailure.map(Self.notStarted) ?? .started(status)
        }
        let events = (try? await service.events(after: nil, of: machine.description, waiting: .zero)) ?? []
        for event in events.reversed() {
            if case .notStartedWhenReady(let explanation) = event.kind {
                return .notStarted(explanation)
            }
        }
        return nil
    }

    // A sentence that follows the creation's, with the command or tool that shows more.
    public func sentence(showing next: String) -> HostText {
        switch self {
        case .started(let status) where status.startWait != nil:
            "It starts once it can: \(host: status.startWait?.summary ?? "")."
        case .started(let status) where status.state == .running:
            "It is running."
        case .started:
            "It is starting; \(host: next) shows when it runs."
        case .notStarted(let explanation):
            "It didn’t start: \(explanation)"
        }
    }
}
