import Darwin
import Dispatch
import Foundation
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVirtualization

// The worker's connections to the guest agent's port, with the framework's connect as a closure (ADR-0250).
@Suite(.timeLimit(.minutes(1))) struct GuestSocketTests {
    let queue = DispatchQueue(label: "com.osmates.tests.machine")

    final class Held: Sendable {
        let answer = Mutex<(@Sendable (Result<Int32, any Error>) -> Void)?>(nil)
    }

    // The host end stands for the framework's connection, and the guest end reads what reaches the guest.
    struct Ends {
        var host: Int32
        var guest: Int32

        init() throws {
            var sockets: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EMFILE) }
            (host, guest) = (sockets[0], sockets[1])
        }

        // 0 once the host end closed.
        func readAtGuest() -> (count: Int, byte: UInt8) {
            var byte: UInt8 = 0
            return (read(guest, &byte, 1), byte)
        }
    }

    @Test func aConnectionTheGuestNeverAnswersFailsAtTheLimit() async throws {
        let held = Held()
        let clock = ManualClock()
        let queue = queue
        let opening = Task {
            try await GuestSocket.open(toPort: 1023, within: .seconds(5), on: queue, clock: clock) { answer in
                held.answer.withLock { $0 = answer }
            }
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(4999))
        #expect(clock.sleepers == 1, "not before the limit")

        clock.advance(by: .milliseconds(1))
        await #expect(
            throws: VirtualizationError.guestAgentUnreachable(
                "nothing in the guest answered a connection to vsock port 1023 within 5 seconds")
        ) { try await opening.value }
    }

    @Test func aConnectionAnsweredPastTheLimitIsClosed() async throws {
        let held = Held()
        let ends = try Ends()
        defer { close(ends.guest) }
        await #expect(throws: VirtualizationError.self) {
            try await GuestSocket.open(toPort: 1023, within: .milliseconds(20), on: queue) { answer in
                held.answer.withLock { $0 = answer }
            }
        }

        held.answer.withLock { $0 }?(.success(ends.host))
        #expect(ends.readAtGuest().count == 0)
    }

    @Test func anAnsweredConnectionIsTheCallers() async throws {
        let ends = try Ends()
        defer { close(ends.guest) }
        let queue = queue
        let connection = try await GuestSocket.open(toPort: 1023, on: queue) { answer in
            queue.async { answer(.success(ends.host)) }
        }

        try connection.write(contentsOf: Data([7]))
        let read = ends.readAtGuest()
        #expect(read.count == 1 && read.byte == 7)
    }

    // The framework's error for a port nobody listens on yet, which the runner's retries read.
    @Test func aResetKeepsItsWords() async throws {
        let reset = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))
        await #expect(throws: VirtualizationError.guestAgentUnreachable(reset.localizedDescription)) {
            try await GuestSocket.open(toPort: 1023, on: queue) { answer in answer(.failure(reset)) }
        }
    }

    @Test func theDuplicateOutlivesTheFrameworksDescriptor() throws {
        let ends = try Ends()
        defer { close(ends.guest) }
        let copy = try GuestSocket.duplicate(ends.host).get()
        defer { close(copy) }
        close(ends.host)

        #expect(write(copy, [UInt8(9)], 1) == 1)
        let read = ends.readAtGuest()
        #expect(read.count == 1 && read.byte == 9)
    }

    @Test func aDescriptorThatCannotBeDuplicatedIsUnreachable() {
        #expect(throws: VirtualizationError.guestAgentUnreachable(String(cString: strerror(EBADF)))) {
            try GuestSocket.duplicate(-1).get()
        }
    }
}
