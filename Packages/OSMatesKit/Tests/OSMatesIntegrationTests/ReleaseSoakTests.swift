import Foundation
import OSMatesTesting
import Testing

extension IntegrationTests {
    @Suite(.enabled(if: ReleaseSoakRun.Settings.current.isEnabled, "Run with make soak."))
    struct ReleaseSoak {
        let environment = IntegrationEnvironment.current

        // One release soak of Windows on the engine, 4 to 6 hours on an M4 Pro; a run cut short, by this limit too,
        // resumes at the next make soak of the same commit in the same boot of the Mac (ADR-0118).
        @Test(.timeLimit(.minutes(600)))
        func soaksWindows() async throws {
            let environment = try #require(environment)
            // The worker's keep-awake lapses between a stop and the next start.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled, reason: "OSMates release soak")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let run = try await ReleaseSoakRun.prepare(in: environment)
            try await run.soak()
            let report = try run.finish()
            if let data = try? report.encoded() {
                Attachment.record(data, named: "release-soak-\(report.run).json")
            }
            for finding in report.allFindings {
                Issue.record(Comment(rawValue: finding.description))
            }
            if let interrupted = report.interrupted {
                Issue.record(Comment(rawValue: "the host interrupted the soak: \(interrupted)"))
            }
        }
    }
}
