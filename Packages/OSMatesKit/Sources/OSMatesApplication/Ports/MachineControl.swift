import Foundation
import OSMatesDomain

public protocol MachineControl: Sendable {
    func screenshot() async throws -> Screenshot
    func displayState() async throws -> DisplayState
    func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait
    // Points are guest pixels on the machine's display.
    func perform(_ actions: [InputAction]) async throws
    // False when the snapshot has no memory and the guest's cached data was not written to its disks first.
    func snapshot(into directory: URL, includingMemory: Bool) async throws -> Bool
    // Waits for the guest agent while the guest boots.
    func guest(_ request: GuestRequest) async throws -> GuestReply
    // At once, without waiting for an agent that is not connected.
    func agentStatus() async -> GuestAgentStatus
    // What the worker has logged while running the machine.
    func workerLog() async throws -> String
}
