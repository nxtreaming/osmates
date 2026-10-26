import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVirtualization

// The framework's console writes into a pipe, which the worker drains into the console log (ADR-0073).
@Suite(.timeLimit(.minutes(1))) struct ConsoleDrainTests {
    let url = URL(filePath: "/machines/dev/serial.log")

    @Test func drainsThePipeIntoTheLog() async throws {
        let pipe = Pipe()
        let logs = FakeConsoleLogs()
        let lines = Mutex<[String]>([])
        let drain = ConsoleDrain(
            reading: pipe.fileHandleForReading,
            into: try logs.open(url) { line in lines.withLock { $0.append(line) } })
        let log = try #require(logs.log(at: url))
        try pipe.fileHandleForWriting.write(contentsOf: Data("[    1.0] Linux\nlogin: ".utf8))
        let deadline = ContinuousClock.now + .seconds(10)
        while log.bytes.count < 23, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(String(decoding: log.bytes, as: UTF8.self) == "[    1.0] Linux\nlogin: ")
        #expect(lines.withLock { $0 } == ["[    1.0] Linux"])
        _ = drain
    }

    // What the guest wrote last reaches the log, and the log closes, before the machine reports its end.
    @Test func endsWithWhatIsLeft() async throws {
        let pipe = Pipe()
        let logs = FakeConsoleLogs()
        let drain = ConsoleDrain(reading: pipe.fileHandleForReading, into: try logs.open(url) { _ in })
        let log = try #require(logs.log(at: url))
        try pipe.fileHandleForWriting.write(contentsOf: Data("Kernel panic - not syncing: x\n".utf8))
        let ended = await withCheckedContinuation { continuation in
            drain.end { continuation.resume(returning: (log.isClosed, log.bytes.count)) }
        }
        #expect(ended.0, "closed first")
        #expect(ended.1 == 30)
    }
}
