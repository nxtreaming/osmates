import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Watches host processes with kqueue's process events, through Dispatch, and reads their start times and parents with
// sysctl's KERN_PROC_PID, as Apple's QA1123 shows (ADR-0077).
public final class SystemProcessMonitor: ProcessMonitor {
    private let sources = Mutex<[UUID: any DispatchSourceProcess]>([:])
    private let queue = DispatchQueue(label: "com.osmates.OSMates.owners")

    public init() {}

    public func owner(_ processIdentifier: Int32) -> MachineOwner? {
        Self.info(of: processIdentifier).map {
            MachineOwner(processIdentifier: processIdentifier, startedAt: Self.startTime(of: $0))
        }
    }

    // The start times are read before and after, so that a process whose identifier another took is not its parent.
    public func parent(of process: MachineOwner) -> MachineOwner? {
        guard let info = Self.info(of: process.processIdentifier),
            MachineOwner(processIdentifier: process.processIdentifier, startedAt: Self.startTime(of: info)) == process
        else { return nil }
        let parent = info.kp_eproc.e_ppid
        guard parent > 0, let found = owner(parent), owner(process.processIdentifier) == process else { return nil }
        return found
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
        if self.owner(owner.processIdentifier) != owner, let taken = sources.withLock({ $0.removeValue(forKey: key) }) {
            taken.cancel()
            exited()
        }
    }

    private static func info(of processIdentifier: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processIdentifier]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
            info.kp_proc.p_pid == processIdentifier
        else { return nil }
        return info
    }

    private static func startTime(of info: kinfo_proc) -> Date {
        Date(timeIntervalSince1970: TimeInterval(info.kp_proc.p_starttime.tv_sec))
    }
}
