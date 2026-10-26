import Foundation
import OSMatesDomain
import Synchronization

// The guest kernel faults a machine's console lines tell of, bounded by `GuestKernelFault.Watch` (ADR-0073). Each
// engine hands it the lines of its console log, on the thread that appended them.
public final class ConsoleFaults: Sendable {
    private let watch = Mutex(GuestKernelFault.Watch())
    private let report: @Sendable (GuestKernelFault) -> Void

    public init(report: @escaping @Sendable (GuestKernelFault) -> Void) {
        self.report = report
    }

    public func read(_ line: String) {
        for fault in watch.withLock({ $0.take(line: line, at: .now) }) {
            report(fault)
        }
    }

    // The engine's guest started over after its panic.
    public func guestRestarted() {
        watch.withLock { $0.guestRestarted() }
    }
}
