import Foundation

// A program of this Mac that did not do what it was run for, with the command, how it ended and what it said. A caller
// maps to an error of its own only what its rule recognizes, and lets any other failure out whole (ADR-0244).
public struct ToolFailure: Error, Hashable, Sendable {
    public enum End: Hashable, Sendable {
        case notStarted(String)
        case timedOut(Duration)
        case exited(Int32)
        case signalled(Int32)
    }

    public var command: String
    public var end: End
    // Standard error, or standard output when the program wrote nothing there, trimmed and cut to `kept` bytes.
    public var said: String

    public static let kept = 2048

    public init(command: String, end: End, said: String = "") {
        self.command = command
        self.end = end
        self.said = said
    }

    // Nil for a run that exited with 0 within its limit. `quotesOutput` false keeps standard output out of `said`, for
    // a program whose output may hold a secret.
    public init?(command: String, ran: ChildProcess.Ran, within limit: Duration, quotesOutput: Bool = true) {
        let end: End
        if ran.timedOut {
            end = .timedOut(limit)
        } else if let signal = ran.signal {
            end = .signalled(signal)
        } else if ran.status != 0 {
            end = .exited(ran.status)
        } else {
            return nil
        }
        self.init(
            command: command, end: end, said: Self.said(errors: ran.errors, output: quotesOutput ? ran.output : nil))
    }

    public static func said(errors: Data, output: Data?) -> String {
        let errors = text(errors)
        return errors.isEmpty ? output.map(text) ?? "" : errors
    }

    private static func text(_ data: Data) -> String {
        String(decoding: data.prefix(kept), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // As a shell takes it, so that it can be pasted into Terminal.
    public static func command(_ program: URL, _ arguments: [String]) -> String {
        command([program.path(percentEncoded: false)] + arguments)
    }

    public static func command(_ words: [String]) -> String {
        words.map(quoted).joined(separator: " ")
    }

    static func quoted(_ word: String) -> String {
        let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { $0.isASCII && safe.contains($0) }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private static let safe = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")

    // How it ended, after the command: "exited with status 1".
    public var ending: String {
        switch end {
        case .notStarted(let reason): "could not start: \(reason)"
        case .timedOut(let limit):
            "did not finish within \(limit.formatted(.units(allowed: [.minutes, .seconds, .milliseconds], width: .wide))) and was ended"
        case .exited(let status): "exited with status \(status)"
        case .signalled(let signal): "was ended by signal \(signal)"
        }
    }
}

extension ToolFailure: CustomStringConvertible, LocalizedError {
    public var description: String {
        if case .notStarted = end {
            return "\(command) \(ending)"
        }
        return "\(command) \(ending)" + (said.isEmpty ? "." : ": \(said)")
    }

    public var errorDescription: String? { description }
}
