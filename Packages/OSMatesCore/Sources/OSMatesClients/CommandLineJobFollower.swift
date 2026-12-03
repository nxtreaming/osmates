import Foundation
import OSMatesApplication
import OSMatesDomain

public enum CommandLineJobFollower {
    // job(_:waiting:) returns only at the job's end or the wait's, so a follower that shows progress asks each second,
    // as MCP and the app do.
    public static let poll = Duration.seconds(1)

    public static func line(_ progress: JobProgress) -> String {
        progress.message.description + (progress.fraction.map { String(format: " (%.0f%%)", $0 * 100) } ?? "")
    }

    public static func follow(_ job: JobStatus, in jobs: any JobService, show: (String) -> Void) async throws
        -> JobStatus
    {
        var status = job
        var follower = JobProgressFollower()
        var shown: String?
        while !status.state.isFinal {
            status = try await jobs.job(job.id, waiting: poll)
            for progress in follower.news(in: status) {
                let line = line(progress)
                if line != shown {
                    show(line)
                    shown = line
                }
            }
        }
        return status
    }
}
