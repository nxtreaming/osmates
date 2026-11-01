import OSMatesTesting
import Testing

// `launchctl print` of the login job, as the update suite reads it after a finish (FX-76).
struct LaunchdJobTests {
    static func printed(state: String, runs: Int, pid: Int32?, lastExit: String) -> String {
        let lines = [
            "gui/501/com.osmates.OSMates.Login = {",
            "\tactive count = \(pid == nil ? 0 : 1)",
            "\tpath = (submitted by smd.42491)",
            "\ttype = Submitted",
            "\tmanaged_by = com.apple.xpc.ServiceManagement",
            "\tstate = \(state)",
            "",
            "\tprogram identifier = Contents/Helpers/osmatesd (mode: 2)",
            "\tparent bundle identifier = com.osmates.OSMates",
            "\tparent bundle version = 0.1.99",
            "\tenvironment = {",
            "\t\tXPC_SERVICE_NAME => com.osmates.OSMates.Login",
            "\t}",
            "",
            "\truns = \(runs)",
        ]
        return (lines + (pid.map { ["\tpid = \($0)"] } ?? []) + ["\tlast exit code = \(lastExit)", "}"])
            .joined(separator: "\n")
    }

    // Group run 8 read this 25 ms after `--finish-update` registered the job, 79 ms before the job exited 0.
    @Test func aRunLaunchdStillHoldsHasNotEnded() {
        let job = LaunchdJob(printed: Self.printed(state: "running", runs: 1, pid: 93991, lastExit: "(never exited)"))
        #expect(job.runs == 1 && job.pid == 93991 && job.lastExit == "(never exited)")
        #expect(job.programIdentifier == "Contents/Helpers/osmatesd (mode: 2)" && job.parentBundleVersion == "0.1.99")
        #expect(!job.hasEnded(after: 0))
    }

    @Test func aRunHasEndedOnceLaunchdCountsItAndHoldsNoProcess() {
        let ended = LaunchdJob(printed: Self.printed(state: "not running", runs: 1, pid: nil, lastExit: "0"))
        #expect(ended.pid == nil && ended.lastExit == "0")
        #expect(ended.hasEnded(after: 0))
        #expect(!ended.hasEnded(after: 1), "a kickstart's run is not counted yet")
        let kickstarted = LaunchdJob(printed: Self.printed(state: "not running", runs: 2, pid: nil, lastExit: "0"))
        #expect(kickstarted.hasEnded(after: 1))
    }
}
