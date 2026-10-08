import Foundation

public enum ClientError: Error, Equatable, Sendable {
    case malformedFile(URL, String)
    case changedSincePlan(URL)
    case commandNotFound(String)
    case commandFailed(String, String)
    case writeFailed(URL, String)
}

extension ClientError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .malformedFile(let file, let reason):
            "\(file.path) could not be read, so it was left unchanged: \(reason)"
        case .changedSincePlan(let file):
            "\(file.path) changed while osmates was editing it. Nothing was written to it; run the command again."
        case .commandNotFound(let name):
            "\(name) is not on PATH. Install it, or add its directory to PATH."
        case .commandFailed(let command, let output):
            "\(command) failed: \(output)"
        case .writeFailed(let file, let reason):
            "\(file.path) could not be written: \(reason)"
        }
    }
}

struct SyntaxError: Error {
    let line: Int
    let reason: String

    init(_ reason: String, at offset: Int, in bytes: [UInt8]) {
        line = bytes[..<min(offset, bytes.count)].count { $0 == UInt8(ascii: "\n") } + 1
        self.reason = reason
    }
}
