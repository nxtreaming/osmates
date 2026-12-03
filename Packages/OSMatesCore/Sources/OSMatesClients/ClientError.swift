import Foundation
import OSMatesDomain

public enum ClientError: Error, Equatable, Sendable {
    public enum HandEdit: Equatable, Sendable {
        case add(String)
        // Lines that go at the end of the file.
        case append(String)
        case remove(String)
    }

    case malformedFile(URL, String)
    case changedSincePlan(URL)
    case commandNotFound(String)
    case commandFailed(String, String)
    // The command ran past its limit, so it was ended.
    case timedOut(String, limit: Duration)
    case writeFailed(URL, String)
    // The file is not writable, so the person makes the change.
    case readOnly(URL, HandEdit)
    // The person wrote the line, so it is theirs to remove.
    case addedByThePerson(URL, line: String)
    // Hermes Agent starts in no named profile it has no folder for, or one that was deleted.
    case missingProfile(URL)
    // A file, or a link to another program, where OSMates would put its own link.
    case notOurs(URL)
    // The name of a Mac's `osmates mcp --mac` entry holds another Mac's, or a server OSMates didn't register.
    case otherMacsEntry(URL, name: String, mac: String?)
}

// One wording for the app and the command line, which names no OSMates command (ADR-0104).
extension ClientError: HostTextConvertible, CustomStringConvertible {
    public var text: HostText {
        switch self {
        case .malformedFile(let file, let reason):
            "\(host: file.path) could not be read, so it was left unchanged: \(host: reason)"
        case .changedSincePlan(let file):
            "\(host: file.path) changed while OSMates was editing it. Nothing was written to it; try again."
        case .commandNotFound(let name):
            "\(host: name) was found neither on the PATH nor in ~/.local/bin, /opt/homebrew/bin or /usr/local/bin."
        case .commandFailed(let command, let output):
            "\(host: command) failed: \(guest: output)"
        case .timedOut(let command, let limit):
            "\(host: command) did not finish within \(host: Self.words(limit)), so OSMates ended it."
        case .writeFailed(let file, let reason):
            "\(host: file.path) could not be written: \(host: reason)"
        case .readOnly(let file, .add(let line)):
            "\(host: file.path) is read-only, so it was left unchanged. Add this line at its top yourself: \(host: line)"
        case .readOnly(let file, .append(let lines)):
            "\(host: file.path) can't be changed, so it was left unchanged. Add these lines at its end yourself:\n\(host: lines)"
        case .readOnly(let file, .remove(let lines)):
            "\(host: file.path) is read-only, so it was left unchanged. Remove these lines from it yourself:\n\(host: lines)"
        case .addedByThePerson(let file, let line):
            "OSMates did not add the Include in \(host: file.path), so it was left there. Remove this line yourself: \(host: line)"
        case .missingProfile(let folder):
            "Hermes Agent has no profile at \(host: folder.path), so nothing was written. Make it with: hermes profile create \(host: folder.lastPathComponent)"
        case .notOurs(let path):
            "\(host: path.path) is not a link OSMates made, so OSMates leaves it alone."
        case .otherMacsEntry(let file, let name, let mac?):
            "\(host: file.path) has \(host: name) for the Mac “\(host: mac)”, so it was left unchanged. A Mac given by its id gets a name of its own."
        case .otherMacsEntry(let file, let name, nil):
            "\(host: file.path) has a server named \(host: name) that OSMates didn't register for a Mac, so it was left unchanged."
        }
    }

    public var description: String {
        text.description
    }

    private static func words(_ limit: Duration) -> String {
        limit.formatted(.units(allowed: [.seconds, .milliseconds], width: .wide))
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
