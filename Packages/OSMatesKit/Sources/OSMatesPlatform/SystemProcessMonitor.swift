import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Watches the host processes that own machines with kqueue's process events, through Dispatch.
public final class SystemProcessMonitor: ProcessMonitor {
    private let sources = Mutex<[UUID: any DispatchSourceProcess]>([:])
    private let queue = DispatchQueue(label: "com.osmates.OSMates.owners")

    public init() {}

    public func owner(_ processIdentifier: Int32) -> MachineOwner? {
        Self.startTime(of: processIdentifier).map {
            MachineOwner(processIdentifier: processIdentifier, startedAt: $0)
        }
    }

    public func watch(_ owner: MachineOwner, exited: @escaping @Sendable () -> Void) {
        let key = UUID()
        let source = DispatchSource.makeProcessSource(
            identifier: owner.processIdentifier, eventMask: .exit, queue: queue)
        // Whichever of the handler and the check below takes the source calls `exited`.
        source.setEventHandler { [weak self] in
            guard let taken = self?.sources.withLock({ $0.removeValue(forKey: key) }) else { return }
            taken.cancel()
            exited()
        }
        sources.withLock { $0[key] = source }
        source.activate()
        // The process may have exited, or another may have its identifier, before the source was watching.
        if Self.startTime(of: owner.processIdentifier) != owner.startedAt,
            let taken = sources.withLock({ $0.removeValue(forKey: key) })
        {
            taken.cancel()
            exited()
        }
    }

    private static func startTime(of processIdentifier: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    }
}
