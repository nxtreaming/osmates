import Foundation

// What `launchctl print` says of a job. A job SMAppService registered names its program inside the app that
// registered it, and that app by its bundle identifier and version, not by its path.
public struct LaunchdJob: Sendable {
    public var programIdentifier: String?
    public var parentBundle: String?
    public var parentBundleVersion: String?
    public var runs: Int
    public var lastExit: String?
    public var pid: Int32?

    public init(printed: String) {
        let lines = printed.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func value(_ key: String) -> String? {
            lines.first { $0.hasPrefix("\(key) = ") }.map { String($0.dropFirst(key.count + 3)) }
        }
        programIdentifier = value("program identifier")
        parentBundle = value("parent bundle identifier")
        parentBundleVersion = value("parent bundle version")
        runs = value("runs").flatMap { Int($0) } ?? 0
        lastExit = value("last exit code")
        pid = value("pid").flatMap { Int32($0) }
    }

    // launchd counts a run when it spawns it, so the run has ended once it holds no process for the job.
    public func hasEnded(after runs: Int) -> Bool {
        self.runs > runs && pid == nil
    }
}
