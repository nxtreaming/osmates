import Foundation
import OSMatesDomain

// An automatic snapshot of a running machine with its policy's memory: one with memory that fails is taken again
// without memory, and memory the machine refuses is an event (ADR-0079 points 3 and 13).
enum AutomaticSave {
    enum Outcome {
        case saved(SnapshotRecord)
        case failed(any Error)
    }

    static func take(_ machine: MachineConfiguration, origin: SnapshotOrigin, on supervisor: VirtualMachineSupervisor)
        async -> Outcome
    {
        let memory = machine.snapshotPolicy.includesMemory
        var refusal: String?
        do {
            return .saved(try await supervisor.takeSnapshot(of: machine, origin: origin, includingMemory: memory))
        } catch {
            guard memory else { return .failed(error) }
            if case .memoryNotSaved(_, let reason) = error as? ServiceError {
                refusal = reason
            }
        }
        do {
            let snapshot = try await supervisor.takeSnapshot(of: machine, origin: origin, includingMemory: false)
            if let refusal {
                await supervisor.announce(.automaticSnapshotWithoutMemory(reason: refusal), for: machine)
            }
            return .saved(snapshot)
        } catch {
            return .failed(error)
        }
    }

    static func reason(_ error: any Error) -> String {
        (error as? ServiceError)?.description ?? String(describing: error)
    }
}
