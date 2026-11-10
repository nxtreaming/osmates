import Darwin
import Foundation
import OSMatesDomain

// Only the console's queue calls it (ADR-0156, ADR-0173).
final class ConsoleTypist: @unchecked Sendable {
    private var driver: ConsoleInputDriver
    private let input: FileHandle

    init(_ words: ConsoleInput, writingTo input: FileHandle) {
        driver = ConsoleInputDriver(words)
        self.input = input
        // A write after the machine stopped fails rather than raise SIGPIPE, which would end the worker.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    var isDone: Bool { driver.isDone }

    // A UTF-8 sequence cut between reads spoils that character only; the prompts are ASCII.
    func read(_ bytes: UnsafeRawBufferPointer) {
        guard !driver.isDone, let reply = driver.read(String(decoding: bytes, as: UTF8.self)) else { return }
        try? input.write(contentsOf: Data(reply.utf8))
    }

    func end() {
        try? input.close()
    }
}
