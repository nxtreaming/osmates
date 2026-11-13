import Foundation
import OSMatesDomain

// What the recorder reads of machines, served by the supervisor (ADR-0101).
public protocol RecordingSource: Sendable {
    // A library machine by its identifier or name, stopped or not; nil for one that is not there.
    func recorded(_ machine: AuditMachine) async -> RecordedMachine?
    func lease(of machine: VirtualMachineID) async -> MachineLease?
    func screenshot(of id: VirtualMachineID) async throws -> Screenshot
    func displayState(of id: VirtualMachineID) async throws -> DisplayState
    func waitForDisplay(of id: VirtualMachineID, until condition: DisplayCondition, timeout: Duration) async throws
        -> DisplayWait
    // False on a machine that does not run; throws when its worker cannot record it (ADR-0101 point 13).
    func startVideo(of id: VirtualMachineID, into file: URL, session: AgentSessionID, limits: VideoLimits) async throws
        -> Bool
    // Nil once the machine's worker is gone, or it has no video of the session.
    func stopVideo(of id: VirtualMachineID, session: AgentSessionID) async -> VideoSummary?
    // Every window front to back, `screen_elements` with scope screen, for a trajectory recording's step (ADR-0203).
    func accessibilityTree(of id: VirtualMachineID) async throws -> AccessibilityTree
}
