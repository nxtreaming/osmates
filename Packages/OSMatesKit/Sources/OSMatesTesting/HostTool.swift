import Foundation
import OSMatesProcess

// A program of the Mac run through ChildProcess, which holds no thread; one still running at its limit is ended.
public enum HostTool {
    public static let limit = Duration.seconds(60)

    public struct TimedOut: Error, CustomStringConvertible {
        public let command: String
        public let limit: Duration

        public var description: String { "\(command) did not finish within \(limit)." }
    }

    public static func run(
        _ path: String, _ arguments: [String] = [], environment: [String: String]? = nil, in folder: URL? = nil,
        input: Data? = nil, errorsInOutput: Bool = false, within limit: Duration = HostTool.limit
    ) async throws -> ChildProcess.Ran {
        let ran = try await ChildProcess.run(
            URL(filePath: path), arguments, environment: environment, in: folder, input: input,
            errorsInOutput: errorsInOutput, within: limit)
        guard !ran.timedOut else {
            throw TimedOut(command: ([path] + arguments).joined(separator: " "), limit: limit)
        }
        return ran
    }
}
