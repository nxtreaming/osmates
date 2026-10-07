import Foundation
import OSMatesDomain

// The guest is untrusted: implementations check every reply against its request.
public protocol GuestAgent: Sendable {
    // A closed connection fails every request; connect again instead.
    var isConnected: Bool { get }
    func run(_ command: GuestCommand) async throws -> GuestCommandResult
    func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk
    func write(_ chunk: GuestFileWrite) async throws
    func setClock(to date: Date) async throws
    func info() async throws -> GuestInfo
}
