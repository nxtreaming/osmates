import Foundation
import OSMatesApplication
import OSMatesDomain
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

    // Blocks until `count` bytes were typed; the suite's time limit ends a wait for a reply that never comes.
    static func read(_ count: Int, from handle: FileHandle) throws -> String {
        var data = Data()
        while data.count < count, let more = try handle.read(upToCount: count - data.count), !more.isEmpty {
            data.append(more)
        }
        return String(decoding: data, as: UTF8.self)
    }

    // An installer boot's sign-in answers the prompts the drain reads, on the pipe the framework reads (ADR-0156).
    @Test func typesTheSignInIntoTheConsoleInput() async throws {
        let output = Pipe()
        let input = Pipe()
        let logs = FakeConsoleLogs()
        let signIn = ConsoleSignIn(prompt: "arch login:", user: "root", password: "pw", command: "sh /run/setup")
        let prompts = ConsolePrompts(.signIn(signIn), writingTo: input.fileHandleForWriting)
        let drain = ConsoleDrain(
            reading: output.fileHandleForReading, into: try logs.open(url) { _ in }, prompts: prompts)
        let log = try #require(logs.log(at: url))
        try output.fileHandleForWriting.write(contentsOf: Data("\r\narch login: ".utf8))
        #expect(try Self.read(5, from: input.fileHandleForReading) == "root\n")
        try output.fileHandleForWriting.write(contentsOf: Data("Password: ".utf8))
        #expect(try Self.read(3, from: input.fileHandleForReading) == "pw\n")
        try output.fileHandleForWriting.write(contentsOf: Data("\r\n[root@arch ~]# ".utf8))
        #expect(try Self.read(14, from: input.fileHandleForReading) == "sh /run/setup\n")
        await withCheckedContinuation { continuation in drain.end { continuation.resume() } }
        #expect(prompts.isDone)
        #expect(log.isClosed)
        #expect(try input.fileHandleForReading.readToEnd() == nil, "the input closes with the console")
    }

    // Ubuntu's installer asks once before it writes the disk, as a line its terminal ends with CR LF (ADR-0173).
    @Test func answersTheInstallersQuestionOnce() async throws {
        let output = Pipe()
        let input = Pipe()
        let logs = FakeConsoleLogs()
        let prompts = ConsolePrompts(.answer(AutoinstallAnswers.confirmation), writingTo: input.fileHandleForWriting)
        let drain = ConsoleDrain(
            reading: output.fileHandleForReading, into: try logs.open(url) { _ in }, prompts: prompts)
        let question = "Confirmation is required to continue.\r\n\r\n\r\nContinue with autoinstall? (yes|no)\r\n"
        try output.fileHandleForWriting.write(contentsOf: Data(question.utf8))
        #expect(try Self.read(4, from: input.fileHandleForReading) == "yes\n")
        #expect(prompts.isDone)
        await withCheckedContinuation { continuation in drain.end { continuation.resume() } }
        #expect(try input.fileHandleForReading.readToEnd() == nil, "nothing more was typed")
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
