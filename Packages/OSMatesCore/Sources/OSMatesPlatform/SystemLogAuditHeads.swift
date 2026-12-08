import Foundation
import OSLog
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess

// The trail's heads in the unified log: logged at notice level, and read back with log(1), whose ndjson names each
// entry's process, image path and user. OSLogStore.local() would need an entitlement Apple does not publish
// (ADR-0098 point 9).
public struct SystemLogAuditHeads: AuditHeads {
    private let subsystem: String
    private let category: String
    private let imagePathSuffix: String
    private let userID: UInt32
    private let bound: Duration
    private let tool: URL
    private let logger: Logger

    public init(
        imagePathSuffix: String, subsystem: String = "com.osmates.OSMates", category: String = "audit",
        userID: UInt32 = getuid(), bound: Duration = .seconds(120), tool: URL = LogShow.tool
    ) {
        self.subsystem = subsystem
        self.category = category
        self.imagePathSuffix = imagePathSuffix
        self.userID = userID
        self.bound = bound
        self.tool = tool
        logger = Logger(subsystem: subsystem, category: category)
    }

    public func publish(_ head: AuditHead) {
        logger.notice("\(head.message, privacy: .public)")
    }

    public func published(from start: Date, to end: Date) async throws -> [AuditHead] {
        let output: Data
        do {
            output = try await LogShow.run(arguments(from: start, to: end), within: bound, tool: tool)
        } catch let failure as ToolFailure {
            throw AuditHeadsError.unreadable(failure.description)
        }
        return try heads(in: output)
    }

    func arguments(from start: Date, to end: Date) -> [String] {
        LogShow.arguments(
            start: start, end: end,
            predicate:
                "subsystem == \"\(subsystem)\" AND category == \"\(category)\" AND processImagePath ENDSWITH \"\(imagePathSuffix)\""
        )
    }

    // Entries that all lack log(1)'s keys mean they changed, which verify says.
    func heads(in output: Data) throws -> [AuditHead] {
        let entries: [LogShow.Entry]
        do {
            entries = try LogShow.entries(in: output)
        } catch let changed as LogShow.KeysChanged {
            throw AuditHeadsError.unreadable(changed.description)
        }
        return entries.compactMap { entry in
            guard entry.userID == userID, entry.processImagePath.hasSuffix(imagePathSuffix), let date = entry.date
            else { return nil }
            return AuditHead(message: entry.eventMessage, source: .systemLog(date: date, pid: entry.processID))
        }
    }
}

public enum AuditHeadsError: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable(String)

    public var description: String {
        switch self {
        case .unreadable(let reason): reason
        }
    }
}
