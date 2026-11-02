import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A caller and its input requests in flight: a person's connection's, or an agent's session's across all its
// connections (ADR-0143). The caller's end goes to osmatesd once the connection or the session has ended and its last
// input request has replied, so that a key_down still on its way goes up too; a request that comes after the end does
// the same once it replies (ADR-0074).
final class SessionInput: Sendable {
    let caller: InputCaller
    private let sessions: any ClientSessions
    private let state = Mutex((inFlight: 0, ended: false))

    init(caller: InputCaller = .client(UUID()), sessions: any ClientSessions) {
        self.caller = caller
        self.sessions = sessions
    }

    // In the session's message handler, before the request's task starts.
    func began() {
        state.withLock { $0.inFlight += 1 }
    }

    func replied() async {
        let due = state.withLock { state in
            state.inFlight -= 1
            return state.ended && state.inFlight == 0
        }
        if due {
            await sessions.sessionEnded(caller)
        }
    }

    func ended() async {
        let due = state.withLock { state in
            state.ended = true
            return state.inFlight == 0
        }
        if due {
            await sessions.sessionEnded(caller)
        }
    }
}
