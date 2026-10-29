import Foundation
import OSMatesDomain

// osmatesd's side of a client's session: its input names the session's caller, and its end comes once the session's
// input requests have replied, so that what only that caller holds goes up (ADR-0074).
public protocol ClientSessions: Sendable {
    func perform(_ actions: [InputAction], on id: VirtualMachineID, by caller: InputCaller, frame: FrameID?)
        async throws
    func sessionEnded(_ caller: InputCaller) async
}
