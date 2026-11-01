import Foundation
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// The login job as launchd runs it at a login, which a test has launchd run with kickstart; removing the session record
// stands in for the new session a login brings (ADR-0123).
extension IntegrationEnvironment {
    static let loginLabel = "com.osmates.OSMates.Login"

    static func launchdJob(_ label: String) -> LaunchdJob? {
        (try? IntegrationEnvironment.run(URL(filePath: "/bin/launchctl"), ["print", "gui/\(getuid())/\(label)"]))
            .map(LaunchdJob.init(printed:))
    }

    var loginJob: LaunchdJob? { Self.launchdJob(Self.loginLabel) }

    // Without asking osmatesd, which a request would start.
    var daemonPid: Int32? { Self.launchdJob(Self.daemonLabel)?.pid }

    var sessionRecord: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/\(StartAtLogin.record)")
    }

    // SIGTERM, as at a logout, and the process gone within 10 s.
    func endDaemon() async throws {
        guard daemonPid != nil else { return }
        try run(URL(filePath: "/bin/launchctl"), "kill", "SIGTERM", "gui/\(getuid())/\(Self.daemonLabel)")
        try #require(try await eventually(timeout: .seconds(10), every: .milliseconds(200)) { daemonPid == nil })
    }

    // A registration or a kickstart only starts the job's run.
    func loginJobEnded(after runs: Int) async throws -> LaunchdJob {
        var last: LaunchdJob?
        try #require(
            try await eventually(timeout: .seconds(60), every: .milliseconds(200)) {
                last = loginJob
                return last?.hasEnded(after: runs) == true
            }, "the login job ran and ended: \(last.map { "\($0)" } ?? "not registered")")
        return try #require(last)
    }

    // launchd runs the job's program with its arguments, as at a login; it has ended when this returns.
    @discardableResult
    func runLoginJob(asANewLogin: Bool) async throws -> LaunchdJob {
        if asANewLogin {
            try? FileManager.default.removeItem(at: sessionRecord)
        }
        let before = try #require(loginJob, "the login job is registered").runs
        try run(URL(filePath: "/bin/launchctl"), "kickstart", "gui/\(getuid())/\(Self.loginLabel)")
        return try await loginJobEnded(after: before)
    }

    // The login job's lines since `date`, from the unified log, each outcome with the executable it ran.
    func loginLog(since date: Date) throws -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return try run(
            URL(filePath: "/usr/bin/log"), "show", "--style", "compact", "--start",
            formatter.string(from: date.addingTimeInterval(-1)), "--predicate",
            "subsystem == \"com.osmates.OSMates\" AND category == \"login\"")
    }

    // Read from the bundles, as the login job reads them, without osmatesd.
    var machinesStartingAtLogin: [String] {
        let library = FileMachineStore.defaultLibrary
        let bundles = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
        let machines = bundles.filter { $0.pathExtension == MachineBundle.pathExtension }.compactMap { bundle in
            try? MachineConfiguration.decode(Data(contentsOf: MachineBundle(url: bundle).configuration))
        }
        return StartAtLogin.candidates(machines).map(\.name)
    }

    // Each registration runs the login job, which acts as a login in a session that had none yet, so a run would start
    // the person's machines, as the update suite refuses machines it did not start.
    func refuseMachinesStartingAtLogin() throws {
        let names = machinesStartingAtLogin
        guard names.isEmpty else {
            throw CommandFailure(
                command: "registering osmatesd",
                output: "\(names.joined(separator: ", ")) start at login, and registering osmatesd here can start "
                    + "them. Turn Start at Login off for this run.")
        }
    }
}
