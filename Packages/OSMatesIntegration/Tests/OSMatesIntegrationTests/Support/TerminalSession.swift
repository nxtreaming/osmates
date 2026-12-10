import Foundation
import Synchronization

// A program in a terminal of its own, as a person runs it: script(1) opens the terminal and stty sizes it. The test
// types into it and reads what it drew, without the escape sequences.
final class TerminalSession {
    // What it printed so far, as the pipe's handler adds it on its own queue.
    private final class Printed: Sendable {
        let data = Mutex(Data())
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let printed = Printed()

    init(_ program: URL, _ arguments: [String], in directory: URL, rows: Int = 50, columns: Int = 160) throws {
        process.executableURL = URL(filePath: "/usr/bin/script")
        process.arguments =
            [
                "-q", "/dev/null", "/bin/sh", "-c", "stty rows \(rows) cols \(columns) && exec \"$0\" \"$@\"",
                program.path,
            ] + arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(["TERM": "xterm-256color"]) { _, new in new }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [printed] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            printed.data.withLock { $0.append(data) }
        }
        try process.run()
    }

    var text: String {
        Self.visible(printed.data.withLock { $0 })
    }

    var isRunning: Bool { process.isRunning }

    func type(_ keys: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data(keys.utf8))
    }

    func waitFor(_ timeout: Duration, _ condition: (String) throws -> Bool) rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        repeat {
            if try condition(text) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        return try condition(text)
    }

    // True when it ended by itself within `timeout`; otherwise script(1) is stopped, which hangs up on the program.
    @discardableResult
    func end(within timeout: Duration) -> Bool {
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        let ended = !process.isRunning
        if !ended {
            process.terminate()
            process.waitUntilExit()
        }
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        return ended
    }

    // The text, without ECMA-48's control sequences, operating system commands, device control strings and
    // two-character escapes.
    static func visible(_ data: Data) -> String {
        let bytes = [UInt8](data)
        let escape: UInt8 = 0x1B
        var kept: [UInt8] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index] == escape, index + 1 < bytes.count else {
                kept.append(bytes[index])
                index += 1
                continue
            }
            let kind = bytes[index + 1]
            index += 2
            switch kind {
            case UInt8(ascii: "["):
                while index < bytes.count, !(0x40...0x7E).contains(bytes[index]) { index += 1 }
                index += 1
            case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"):
                while index < bytes.count, bytes[index] != 0x07, bytes[index] != escape { index += 1 }
                index += index < bytes.count && bytes[index] == escape ? 2 : 1
            case UInt8(ascii: "("), UInt8(ascii: ")"):
                index += 1
            default:
                break
            }
        }
        return String(decoding: kept, as: UTF8.self)
    }
}
