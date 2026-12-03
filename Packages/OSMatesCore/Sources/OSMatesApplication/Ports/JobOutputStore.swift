import Foundation
import OSMatesDomain

// Keeps what jobs write while they are kept, readable from any offset (ADR-0031).
public protocol JobOutputStore: Sendable {
    func append(_ data: Data, to stream: GuestOutputStream, of job: JobID) async throws
    func read(_ stream: GuestOutputStream, of job: JobID, at offset: UInt64, length: Int) async throws -> Data
    func remove(_ job: JobID) async
}
