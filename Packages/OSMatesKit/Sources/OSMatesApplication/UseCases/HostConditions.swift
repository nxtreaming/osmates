import Foundation
import OSMatesDomain

// The Mac's memory pressure and thermal state for osmatesd's notices and scheduled work, logged at each change
// (ADR-0170). It never touches a guest: a guest keeps its memory and its processors whatever the Mac says.
public actor HostConditions {
    private let memory: any HostMemoryPressure
    private let thermal: any HostThermalState
    private let log: @Sendable (String) -> Void
    public private(set) var current = HostCondition.calm
    private var followers: [UUID: AsyncStream<HostCondition>.Continuation] = [:]

    public init(
        memory: any HostMemoryPressure, thermal: any HostThermalState,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.memory = memory
        self.thermal = thermal
        self.log = log
    }

    // Until cancelled or both sources end.
    public func run() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await level in self.memory.levels {
                    await self.take { $0.memory = level }
                }
            }
            group.addTask {
                for await level in self.thermal.levels {
                    await self.take { $0.thermal = level }
                }
            }
        }
        for follower in followers.values {
            follower.finish()
        }
        followers = [:]
    }

    // The condition now, then each change.
    public func changes() -> AsyncStream<HostCondition> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: HostCondition.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        followers[id] = continuation
        continuation.yield(current)
        continuation.onTermination = { _ in
            Task { await self.forget(id) }
        }
        return stream
    }

    private func forget(_ id: UUID) {
        followers[id] = nil
    }

    private func take(_ change: (inout HostCondition) -> Void) {
        var next = current
        change(&next)
        guard next != current else { return }
        current = next
        log("The Mac's \(next)")
        for follower in followers.values {
            follower.yield(next)
        }
    }
}
