import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd's side of clients' sessions, which records the sessions that ended.
public final class FakeClientSessions: ClientSessions {
    private let ended = Mutex<[InputCaller]>([])

    public init() {}

    public var endedSessions: [InputCaller] {
        ended.withLock { $0 }
    }

    public func perform(
        _ actions: [InputAction], on id: VirtualMachineID, by caller: InputCaller, frame: FrameID?
    ) async throws {}

    public func sessionEnded(_ caller: InputCaller) async {
        ended.withLock { $0.append(caller) }
    }
}
