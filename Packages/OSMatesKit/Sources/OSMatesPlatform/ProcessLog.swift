import Foundation
import OSLog

// What this process has logged, which it may read without privileges.
public enum ProcessLog {
    public static func entries(subsystem: String = "com.osmates.OSMates") throws -> String {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        return try store.getEntries(matching: predicate).compactMap { $0 as? OSLogEntryLog }
            .map { "\($0.date.formatted(.iso8601))  \($0.category)  \($0.composedMessage)" }
            .joined(separator: "\n")
    }
}
