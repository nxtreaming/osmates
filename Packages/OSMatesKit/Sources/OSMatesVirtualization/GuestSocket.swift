import Darwin
import Dispatch
import Foundation
import OSMatesDomain

// A connection to a port in the guest. The guest's kernel answers a request at once, or never: macOS drops one that
// reaches the agent between its bind and its listen, and a wait without a limit would hold its caller's retries for
// the rest of the run (ADR-0250).
enum GuestSocket {
    // As on the OSMates engine (ADR-0187).
    static let answerLimit = Duration.seconds(5)

    // `connect` answers once with a descriptor the caller then owns; one answered past the limit is closed.
    nonisolated(nonsending) static func open(
        toPort port: UInt32, within limit: Duration = answerLimit, on queue: DispatchQueue,
        clock: any Clock<Duration> = SuspendingClock(),
        _ connect: (_ answer: @escaping @Sendable (Result<Int32, any Error>) -> Void) -> Void
    ) async throws -> FileHandle {
        let descriptor: Int32
        do {
            descriptor = try await FrameworkDeadline.run(
                within: limit, on: queue, clock: clock,
                late: { result in
                    if case .success(let late) = result { close(late) }
                }, connect)
        } catch is FrameworkDeadline.Passed {
            throw VirtualizationError.guestAgentUnreachable(
                "nothing in the guest answered a connection to vsock port \(port) within \(limit.spoken)")
        } catch let error as VirtualizationError {
            throw error
        } catch {
            throw VirtualizationError.guestAgentUnreachable(error.localizedDescription)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    // The framework's connection object closes its own descriptor; the duplicate outlives it.
    static func duplicate(_ descriptor: Int32) -> Result<Int32, any Error> {
        let copy = dup(descriptor)
        guard copy >= 0 else {
            return .failure(VirtualizationError.guestAgentUnreachable(String(cString: strerror(errno))))
        }
        return .success(copy)
    }
}
