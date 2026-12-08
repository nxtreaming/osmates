import Foundation
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

extension IntegrationTests {
    @Suite(.enabled(if: WeekSoakRun.Settings.current.isEnabled, "Run with make soak-week."))
    struct WeekSoak {
        let environment = IntegrationEnvironment.current

        // 336 hours at most and a day of slack; a run this limit cuts goes on at the next make soak-week (ADR-0211).
        @Test(.timeLimit(.minutes(15 * 24 * 60)))
        func soaksAWeek() async throws {
            let environment = try #require(environment)
            // The run's own pauses and the gaps between its commands leave the Mac nothing that keeps it awake.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled, reason: "OSMates week soak")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let (run, soak) = try await WeekSoakRun.prepare(in: environment)
            try await soak.run()
            let report = try run.finish(soak)
            if let data = try? report.encoded() {
                Attachment.record(data, named: "week-soak-\(report.run).json")
            }
            for finding in report.allFindings {
                Issue.record(Comment(rawValue: finding.description))
            }
            if let interrupted = report.interrupted {
                Issue.record(Comment(rawValue: "the host interrupted the week's soak: \(interrupted)"))
            }
        }
    }
}
