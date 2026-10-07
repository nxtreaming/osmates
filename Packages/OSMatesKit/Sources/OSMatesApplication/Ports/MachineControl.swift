import Foundation
import OSMatesDomain

public protocol MachineControl: Sendable {
    func screenshot() async throws -> Screenshot
    // Points are guest pixels on the machine's display.
    func perform(_ actions: [InputAction]) async throws
    func snapshot(into directory: URL, includingMemory: Bool) async throws
    func run(_ command: GuestCommand) async throws -> GuestCommandResult
    func readFile(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk
    func writeFile(_ chunk: GuestFileWrite) async throws
    func guestInfo() async throws -> GuestInfo
}
