import Foundation

// osmatesd checks the process identifier `worker.lock` names before it acts on it (ADR-0063).
public struct WorkerLock: Codable, Hashable, Sendable {
    public var pid: Int32

    public init(pid: Int32) {
        self.pid = pid
    }
}
