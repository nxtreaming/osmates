import Darwin
import Foundation
import OSMatesDomain

// Only the console's queue calls it (ADR-0156).
final class ConsoleTypist: @unchecked Sendable {
    private var driver: ConsoleSignInDriver
    private let input: FileHandle

    init(_ signIn: ConsoleSignIn, writingTo input: FileHandle) {
        driver = ConsoleSignInDriver(signIn)
        self.input = input
        // A write after the machine stopped fails rather than raise SIGPIPE, which would end the worker.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    var step: ConsoleSignInDriver.Step { driver.step }

    // A UTF-8 sequence cut between reads spoils that character only; the prompts are ASCII.
    func read(_ bytes: UnsafeRawBufferPointer) {
        guard driver.step != .done, let reply = driver.read(String(decoding: bytes, as: UTF8.self)) else { return }
        try? input.write(contentsOf: Data(reply.utf8))
    }

    func end() {
        try? input.close()
    }
}
