import ArgumentParser
import Darwin
import Foundation
import OSMatesDomain

// A secret from standard input when it is not a terminal, else typed at the terminal without echo; it never comes from
// an argument, which other processes can read.
enum SecretInput {
    // A terminal line holds fewer than MAX_CANON (1024) bytes, and readpassphrase keeps one less than its buffer.
    static let longestTyped = 1022

    static func read(prompt: String) throws -> Data {
        isatty(STDIN_FILENO) == 1 ? try typed(prompt: prompt) : try piped()
    }

    // Up to the longest value, without one trailing line break.
    static func piped() throws -> Data {
        let limit = Credential.longestValue + 2
        var data = try FileHandle.standardInput.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            data.resetBytes(in: data.indices)
            throw ValidationError("The value is longer than \(Credential.longestValue) bytes.")
        }
        return trimmed(data)
    }

    static func trimmed(_ data: Data) -> Data {
        var data = data
        if data.last == UInt8(ascii: "\n") {
            data.removeLast()
            if data.last == UInt8(ascii: "\r") {
                data.removeLast()
            }
        }
        return data
    }

    private static func typed(prompt: String) throws -> Data {
        var buffer = [CChar](repeating: 0, count: longestTyped + 2)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY | RPP_ECHO_OFF) != nil else {
            throw ValidationError("The value could not be read from the terminal.")
        }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        guard length <= longestTyped else {
            throw ValidationError(
                "A terminal line can't hold a value this long; pipe it to standard input instead, as with "
                    + "`pbpaste | osmates credential add ...`.")
        }
        return Data(buffer[..<length].map { UInt8(bitPattern: $0) })
    }
}
