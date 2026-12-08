import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess

// The unified log through log(1), which takes administrators only (ADR-0100 point 4).
public struct SystemLog: SystemLogReader {
    private let app: String
    private let userID: UInt32
    private let tool: URL

    // `app` is the OSMates.app whose Sparkle the log keeps root's entries of.
    public init(app: String, userID: UInt32 = getuid(), tool: URL = LogShow.tool) {
        self.app = app
        self.userID = userID
        self.tool = tool
    }

    public func entries(in interval: DateInterval, predicate: String, within limit: Duration) async throws
        -> [SystemLogEntry]
    {
        let output: Data
        do {
            output = try await LogShow.run(
                LogShow.arguments(start: interval.start, end: interval.end, predicate: predicate), within: limit,
                tool: tool)
        } catch let failure as ToolFailure {
            switch failure.end {
            case .timedOut: throw SystemLogProblem.timedOut
            case .exited where failure.said.contains("Must be admin") || failure.said.contains("Must be root"):
                throw SystemLogProblem.notAdministrator(failure.said)
            default: throw SystemLogProblem.failed(failure.description)
            }
        }
        let entries: [LogShow.Entry]
        do {
            entries = try LogShow.entries(in: output)
        } catch {
            throw SystemLogProblem.keysChanged(String(describing: error))
        }
        return entries.compactMap(convert)
    }

    func convert(_ entry: LogShow.Entry) -> SystemLogEntry? {
        let process = (entry.processImagePath as NSString).lastPathComponent
        guard
            DiagnosticsLog.keeps(
                userID: entry.userID, of: userID, process: process, imagePath: entry.processImagePath, app: app),
            let date = entry.date
        else { return nil }
        return SystemLogEntry(
            date: date, process: process, processID: entry.processID,
            subsystem: entry.subsystem.flatMap { $0.isEmpty ? nil : $0 },
            category: entry.category.flatMap { $0.isEmpty ? nil : $0 }, level: entry.messageType.map(Self.level),
            message: entry.eventMessage)
    }

    // log(1)'s Default is what Logger.notice writes.
    static func level(_ messageType: String) -> String {
        messageType == "Default" ? "notice" : messageType.lowercased()
    }
}
