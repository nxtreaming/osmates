import Foundation
import Network
import OSMatesDomain
import Synchronization

extension SSHDialer {
    // After a connect failed: whether macOS denied the local network to the app responsible for this process, as
    // Network.framework's path says. The alert may not show for a process that ends at once (TN3179).
    public static func localNetworkDenied(
        _ address: OSMatesDomain.IPv4Address, port: UInt16, within wait: Duration = .seconds(2)
    ) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(address.description), port: port, using: .tcp)
        let queue = DispatchQueue(label: "com.osmates.OSMates.ssh-dialer")
        let denied = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer = Answer(continuation)
            connection.pathUpdateHandler = { path in
                if path.unsatisfiedReason == .localNetworkDenied { answer.give(true) }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .waiting, .failed:
                    answer.give(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
                case .ready, .cancelled:
                    answer.give(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + wait / .seconds(1)) {
                answer.give(false)
            }
        }
        connection.cancel()
        return denied
    }

    // The first answer resumes the wait; later ones are dropped.
    private final class Answer: Sendable {
        private let continuation: Mutex<CheckedContinuation<Bool, Never>?>

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = Mutex(continuation)
        }

        func give(_ value: Bool) {
            continuation.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }?.resume(returning: value)
        }
    }
}
