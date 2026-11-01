import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

struct JobCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "job",
        abstract: "List, follow, read and cancel the long operations osmatesd runs as jobs.",
        discussion: "Jobs are kept for an hour after they end, and until osmatesd restarts.",
        subcommands: [List.self, Status.self, Output.self, Cancel.self]
    )

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(abstract: "List the jobs, oldest first.")

        @OptionGroup var output: OutputOptions<[JobStatus]>

        func run() async throws {
            let jobs = try await makeService().jobs()
            if output.json {
                try output.printJSON(jobs)
                return
            }
            for job in jobs {
                let state = job.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)
                print("\(job.id)  \(state)  \(job.summary)")
            }
        }
    }

    struct Status: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(abstract: "Show a job, or follow it to its end with --wait.")

        @Argument(help: "The job's id.", transform: jobID)
        var job: JobID

        @Flag(help: "Wait for the job to end, showing its progress.")
        var wait = false

        @OptionGroup var output: OutputOptions<JobStatus>

        func run() async throws {
            let service = makeService()
            var status = try await service.job(job, waiting: .zero)
            if wait {
                status = try await follow(status, in: service, quiet: output.json)
            }
            if output.json {
                try output.printJSON(status)
                return
            }
            let progress = status.progress.map { " (\($0.message))" } ?? ""
            print("\(status.id): \(status.summary): \(status.state.rawValue)\(progress)")
            if let failure = status.failure {
                print(failure)
            }
        }
    }

    struct Output: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print a job's output, and with --follow keep printing it until the job ends.")

        @Argument(help: "The job's id.", transform: jobID)
        var job: JobID

        @Flag(help: "Keep printing until the job ends.")
        var follow = false

        func run() async throws {
            let service = makeService()
            if follow {
                try await stream(job, from: service)
                return
            }
            for stream in GuestOutputStream.allCases {
                var offset: UInt64 = 0
                while true {
                    let chunk = try await service.jobOutput(
                        job, stream: stream, at: offset, length: GuestProcessLimits.maximumChunk, waiting: .zero)
                    (stream == .standardOutput ? FileHandle.standardOutput : .standardError).write(chunk.data)
                    offset += UInt64(chunk.data.count)
                    if chunk.data.isEmpty || chunk.isEnd { break }
                }
            }
        }
    }

    struct Cancel: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop a job; a program it runs is killed.")

        @Argument(help: "The job's id.", transform: jobID)
        var job: JobID

        func run() async throws {
            try await makeService().cancelJob(job)
            print("Asked job \(job) to stop.")
        }
    }
}

func jobID(_ text: String) throws -> JobID {
    guard let id = JobID(text) else { throw ValidationError("\"\(text)\" is not a job id, such as job-1a2b3c4d5e6f.") }
    return id
}
