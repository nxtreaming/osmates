import Foundation
import OSMatesApplication
import Testing

@Suite(.timeLimit(.minutes(1))) struct PipeDrainTests {
    // HostFiles' bsdtar may have two waiters ask for its complaint before the pipe ends.
    @Test func everyWaiterGetsWhatWasKept() async throws {
        let pipe = Pipe()
        let drain = PipeDrain(keeping: 4)
        drain.start(pipe.fileHandleForReading)
        let waiters = (0..<2).map { _ in Task { await drain.data() } }
        try await Task.sleep(for: .milliseconds(50))
        try pipe.fileHandleForWriting.write(contentsOf: Data("abcdef".utf8))
        try pipe.fileHandleForWriting.close()

        for waiter in waiters {
            #expect(try await withDeadline(.seconds(30)) { await waiter.value } == Data("abcd".utf8))
        }
    }
}
