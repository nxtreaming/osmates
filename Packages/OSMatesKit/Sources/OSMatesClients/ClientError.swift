import Foundation

public enum ClientError: Error, Equatable, Sendable {
    public enum HandEdit: Equatable, Sendable {
        case add(String)
        case remove(String)
    }

    case malformedFile(URL, String)
    case changedSincePlan(URL)
    case commandNotFound(String)
    case commandFailed(String, String)
    case writeFailed(URL, String)
    // The file is not writable, so the person makes the change.
    case readOnly(URL, HandEdit)
    // The person wrote the line, so it is theirs to remove.
    case addedByThePerson(URL, line: String)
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
        case .readOnly(let file, .add(let line)):
            "\(file.path) is read-only, so it was left unchanged. Add this line at its top yourself: \(line)"
        case .readOnly(let file, .remove(let lines)):
            "\(file.path) is read-only, so it was left unchanged. Remove these lines from it yourself:\n\(lines)"
        case .addedByThePerson(let file, let line):
            "OSMates did not add the Include in \(file.path), so it was left there. Remove this line yourself: \(line)"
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
