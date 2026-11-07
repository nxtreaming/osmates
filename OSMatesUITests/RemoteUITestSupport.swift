import Foundation
import Synchronization
import XCTest

enum RemoteUITestSupport {
    // `osmates remote pair` as the other Mac: it asks on a terminal, so script(1) gives it one, and the test reads what
    // it prints and types its answers.
    final class PairingCommand {
        // What it printed so far, as the pipe's handler adds it on its own queue.
        private final class Printed: Sendable {
            let text = Mutex("")
        }

        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let printed = Printed()

        init(_ arguments: [String]) throws {
            process.executableURL = URL(filePath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", UITestSupport.cli.path(percentEncoded: false)] + arguments
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            output.fileHandleForReading.readabilityHandler = { [printed] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                printed.text.withLock { $0 += String(decoding: data, as: UTF8.self) }
            }
            try process.run()
        }

        var text: String {
            printed.text.withLock { $0 }
        }

        // How many times, as the host, it asked for the code the other Mac shows.
        var codeAsks: Int {
            text.ranges(of: "Type the code").count
        }

        @discardableResult
        func waitFor(_ words: String, timeout: TimeInterval) -> Bool {
            UITestSupport.waitUntil(timeout: timeout) { self.text.contains(words) }
        }

        // The 6 digits it says to type on the host.
        func code(timeout: TimeInterval) -> String? {
            _ = UITestSupport.waitUntil(timeout: timeout) { self.text.firstMatch(of: /Type (\d{6}) on/) != nil }
            return text.firstMatch(of: /Type (\d{6}) on/).map { String($0.output.1) }
        }

        func send(_ line: String) {
            input.fileHandleForWriting.write(Data((line + "\n").utf8))
        }

        func end() {
            output.fileHandleForReading.readabilityHandler = nil
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }
    }

    // The names `osmates remote devices --json` lists, those that may connect here and those this Mac reaches.
    static func pairedNames() throws -> (paired: [String], reached: [String]) {
        let listed = try UITestSupport.osmates("remote", "devices", "--json")
        let devices = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any]
        func names(_ key: String) -> [String] {
            (devices?[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
        return (names("paired"), names("reached"))
    }
}
