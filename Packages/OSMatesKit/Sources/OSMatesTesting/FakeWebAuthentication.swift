import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The person's browser: each page it opens ends as `answer` says.
public final class FakeWebAuthentication: WebAuthentication {
    public enum Answer: Sendable {
        // The page ends at this address.
        case link(URL)
        case failure(WebAuthenticationError)
        // The page stays open until the sign-in's task is cancelled, as a session closes then.
        case open
    }

    private let state: Mutex<(answer: Answer, opened: [URL], callbacks: [BrowserCallback])>

    public init(_ answer: Answer) {
        state = Mutex((answer, [], []))
    }

    public var opened: [URL] { state.withLock { $0.opened } }
    public var callbacks: [BrowserCallback] { state.withLock { $0.callbacks } }

    public func authenticate(at url: URL, callback: BrowserCallback) async throws -> URL {
        let answer = state.withLock { state in
            state.opened.append(url)
            state.callbacks.append(callback)
            return state.answer
        }
        switch answer {
        case .link(let url):
            return url
        case .failure(let error):
            throw error
        case .open:
            try? await Task.sleep(for: .seconds(3_600))
            throw WebAuthenticationError.cancelled
        }
    }
}
