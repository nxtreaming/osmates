import Darwin
import Foundation
import OSMatesApplication
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesStorage

// A console log that never makes the guest's console wait for the Mac's disk (ADR-0073).
@Suite(.timeLimit(.minutes(1))) final class FileConsoleLogTests {
    let folder: URL
    var url: URL { folder.appending(path: "serial.log") }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "osmates-console-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    final class Lines: Sendable {
        let lines = Mutex<[(line: String, thread: UInt64)]>([])

        func take(_ line: String) {
            var thread: UInt64 = 0
            pthread_threadid_np(nil, &thread)
            lines.withLock { $0.append((line, thread)) }
        }

        var all: [String] { lines.withLock { $0.map(\.line) } }
    }

    // A write(2) that a test holds until it lets go, or fails.
    final class Gate: Sendable {
        let state = Mutex((held: true, failing: Int32(0), calls: 0))
        let release = DispatchSemaphore(value: 0)

        func write(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) -> Int {
            let (held, failing) = state.withLock { state -> (Bool, Int32) in
                state.calls += 1
                return (state.held, state.failing)
            }
            if held {
                release.wait()
            }
            if failing != 0 {
                return -Int(failing)
            }
            return Darwin.write(descriptor, bytes.baseAddress, bytes.count)
        }

        func open() {
            state.withLock { $0.held = false }
            release.signal()
        }
    }

    func append(_ text: String, to log: any ConsoleLog) {
        Array(text.utf8).withUnsafeBytes { log.append($0) }
    }

    var contents: String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    @Test func writesWhatTheGuestPrints() throws {
        try Data("an earlier run".utf8).write(to: url)
        let log = try FileConsoleLogs().open(url) { _ in }
        #expect(contents == "", "emptied at open")
        append("[    0.000000] Booting Linux\n", to: log)
        append("login: ", to: log)
        log.close(within: .seconds(5))
        #expect(contents == "[    0.000000] Booting Linux\nlogin: ", "a prompt without its line end too")
    }

    // 2 MiB of one-byte appends all return while the file's write waits, and what did not fit is counted.
    @Test func neverWaitsForTheFile() throws {
        let gate = Gate()
        let log = try FileConsoleLogs(write: gate.write, limits: FileConsoleLog.Limits()).open(url) { _ in }
        var byte: UInt8 = 0x61
        for _ in 0..<(2 << 20) {
            withUnsafeBytes(of: &byte) { log.append($0) }
        }
        #expect(gate.state.withLock { $0.calls } <= 1, "every append returned while the first write waits")
        gate.open()
        log.close(within: .seconds(5))
        let text = contents
        let kept = text.prefix { $0 == "a" }.count
        let note = try #require(
            text.firstMatch(
                of:
                    /\[OSMates dropped ([0-9]+) bytes of console output: the guest printed it faster than the Mac's disk took it\]/
            ))
        #expect(kept >= 1 << 20, "a MiB waited for the file")
        #expect(kept + (Int(note.1) ?? 0) == 2 << 20, "every byte kept or counted")
    }

    @Test func marksWhatItDropped() throws {
        let gate = Gate()
        let log = try FileConsoleLogs(write: gate.write, limits: FileConsoleLog.Limits(pending: 8)).open(url) { _ in }
        func waitForWrite(_ count: Int) throws {
            try eventuallyOnThisThread { gate.state.withLock { $0.calls } >= count }
        }
        // The writer holds "held" in its first write, so the next 8 bytes fill what waits and "lost" finds no room.
        append("held", to: log)
        try waitForWrite(1)
        append("12345678", to: log)
        append("lost", to: log)
        gate.open()
        try waitForWrite(2)
        append("next\n", to: log)
        log.close(within: .seconds(5))
        #expect(
            contents
                == "held12345678\n[OSMates dropped 4 bytes of console output: the guest printed it faster than the Mac's disk took it]\nnext\n"
        )
    }

    @Test func handsOverLinesTheFileDrops() throws {
        let gate = Gate()
        let lines = Lines()
        let log = try FileConsoleLogs(write: gate.write, limits: FileConsoleLog.Limits(pending: 4)).open(url) {
            lines.take($0)
        }
        append("first line\nsecond line\n", to: log)
        #expect(lines.all == ["first line", "second line"])
        gate.open()
        log.close(within: .seconds(5))
    }

    @Test func dropsWhatAFullVolumeRefuses() throws {
        let gate = Gate()
        gate.state.withLock { $0.failing = ENOSPC }
        let log = try FileConsoleLogs(write: gate.write, limits: FileConsoleLog.Limits()).open(url) { _ in }
        append("refused\n", to: log)
        gate.open()
        // The write read its failure as it was called.
        try eventuallyOnThisThread { gate.state.withLock { $0.calls } > 0 }
        gate.state.withLock { $0.failing = 0 }
        append("landed\n", to: log)
        log.close(within: .seconds(5))
        #expect(
            contents
                == "\n[OSMates dropped 8 bytes of console output: the volume refused it: No space left on device]\nlanded\n"
        )
    }

    @Test func stopsAtTheRunsLimit() throws {
        let log = try FileConsoleLogs(
            write: { Darwin.write($0, $1.baseAddress, $1.count) }, limits: FileConsoleLog.Limits(file: 10)
        ).open(url) { _ in }
        append("0123456789abcdef", to: log)
        append("more", to: log)
        log.close(within: .seconds(5))
        #expect(contents.hasPrefix("0123456789\n[OSMates dropped 10 bytes of console output: the log reached"))
    }

    @Test func handsOverWholeLines() throws {
        let lines = Lines()
        let log = try FileConsoleLogs().open(url) { lines.take($0) }
        var thread: UInt64 = 0
        pthread_threadid_np(nil, &thread)
        append("[ 1.0] one\r\n[ 2.0] tw", to: log)
        append("o\n" + String(repeating: "x", count: 3 << 10) + "\n", to: log)
        append("no end yet", to: log)
        log.close(within: .seconds(5))
        let taken = lines.lines.withLock { $0 }
        #expect(taken.map(\.line) == ["[ 1.0] one", "[ 2.0] two", String(repeating: "x", count: 1 << 10)])
        #expect(taken.allSatisfy { $0.thread == thread }, "on the appending thread")
    }

    // A write the disk never ends: close gives up at its limit on the log's clock.
    @Test func closesWithinItsLimit() async throws {
        let gate = Gate()
        let clock = ManualClock()
        let log = try FileConsoleLogs(write: gate.write, clock: clock).open(url) { _ in }
        append("held\n", to: log)
        let closing = TestThread { log.close(within: .milliseconds(200)) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(199))
        #expect(try await closing.value(within: .milliseconds(100)) == nil, "it waits for the write until its limit")
        clock.advance(by: .milliseconds(1))
        #expect(try await closing.value(within: .seconds(20)) != nil)
        gate.open()
    }

    @Test func takesAppendsFromManyThreads() async throws {
        let lines = Lines()
        let log = try FileConsoleLogs().open(url) { lines.take($0) }
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<4 {
                group.addTask {
                    for index in 0..<500 {
                        Array("w\(writer) \(index)\n".utf8).withUnsafeBytes { log.append($0) }
                    }
                }
            }
        }
        log.close(within: .seconds(5))
        #expect(contents.split(separator: "\n").count == 2000)
        #expect(lines.all.count == 2000)
    }
}
