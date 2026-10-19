import Foundation
import OSMatesDomain

// The lock a worker holds on a staging bundle while it installs, which names it to osmatesd (ADR-0063).
public protocol BundleLock: Sendable {
    // Throws `BundleLockError.held` while another process holds it.
    func acquire(at file: URL, holder: Int32) async throws -> any BundleLease
    // Nil when no process holds it, or when its holder wrote no process identifier.
    func holder(at file: URL) async -> WorkerLock?
}

// The lock goes with the lease, or with the process.
public protocol BundleLease: AnyObject, Sendable {}

public enum BundleLockError: Error, Hashable, Sendable, CustomStringConvertible {
    case held(WorkerLock?)
    // The volume has no advisory locks.
    case unsupported(URL)
    case failed(URL, String)

    public var description: String {
        switch self {
        case .held(let holder?): "Process \(holder.pid) holds the lock."
        case .held(nil): "Another process holds the lock."
        case .unsupported(let file): "The volume of \(file.path) has no advisory locks."
        case .failed(let file, let reason): "\(file.path) cannot be locked: \(reason)"
        }
    }
}
