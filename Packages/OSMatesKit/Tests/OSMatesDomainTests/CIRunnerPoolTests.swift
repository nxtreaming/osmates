import Foundation
import OSMatesDomain
import Testing

// A pool's definition, its runners' labels and program, and the GitLab executor's shapes (ADR-0184).
@Suite struct CIRunnerPoolTests {
    static func pool(
        name: String = "linux-ci", slots: Int = 2, github: String = "octo-org/app", labels: [String] = []
    ) throws -> CIRunnerPool {
        CIRunnerPool(
            name: name, source: "debian-ci", slots: slots, github: try GitHubRunnerScope(parsing: github),
            credential: "github-runners", labels: labels)
    }

    @Test func takesAPlainPool() throws {
        let pool = try Self.pool()

        try pool.validate()
        #expect(pool.api.absoluteString == "https://api.github.com")
        #expect(pool.runnerGroup == 1)
        #expect(pool.github.runnersPath == "repos/octo-org/app/actions/runners")
        #expect(try GitHubRunnerScope(parsing: "octo-org").runnersPath == "orgs/octo-org/actions/runners")
    }

    @Test(arguments: ["", "-ci", "ci-", "Linux", "ci_runner", String(repeating: "a", count: 31)])
    func refusesAName(_ name: String) throws {
        #expect(throws: CIRunnerError.invalidName(name)) { try Self.pool(name: name).validate() }
    }

    @Test func refusesSlotsOutsideTheRange() throws {
        #expect(throws: CIRunnerError.invalidSlots(0)) { try Self.pool(slots: 0).validate() }
        #expect(throws: CIRunnerError.invalidSlots(17)) { try Self.pool(slots: 17).validate() }
        try Self.pool(slots: 16).validate()
    }

    // ADR-0017: two macOS machines at once on a Mac.
    @Test func aMacOSPoolHasAtMostTwoSlots() throws {
        try Self.pool(slots: 2).validate(for: .macOS)
        #expect(throws: CIRunnerError.tooManyMacOSSlots(3)) { try Self.pool(slots: 3).validate(for: .macOS) }
        try Self.pool(slots: 3).validate(for: .linux)
        try Self.pool(slots: 3).validate(for: .windows)
    }

    // A scope is one or two path segments that GitHub's names allow, never a way out of the runners' path.
    @Test(arguments: ["", "a/b/c", "../x", "octo/..", "octo/.", "-octo", "octo org", "octo/app?x", "octo/a%2Fb"])
    func refusesAScope(_ text: String) {
        #expect(throws: CIRunnerError.self) { try GitHubRunnerScope(parsing: text) }
    }

    @Test func refusesAnAPIThatIsNotHTTPS() throws {
        for text in ["http://api.github.com", "https://api.github.com/?x=1", "https://user:pw@api.github.com"] {
            var pool = try Self.pool()
            pool.api = try #require(URL(string: text))
            #expect(throws: CIRunnerError.invalidAPI(text)) { try pool.validate() }
        }
        var enterprise = try Self.pool()
        enterprise.api = try #require(URL(string: "https://github.example.com/api/v3"))
        try enterprise.validate()
    }

    @Test func refusesALabel() throws {
        for label in ["", "a b", "a,b", String(repeating: "x", count: 257)] {
            #expect(throws: CIRunnerError.invalidLabel(label)) { try Self.pool(labels: [label]).validate() }
        }
        let many = (0..<98).map { "l\($0)" }
        #expect(throws: CIRunnerError.tooManyLabels(98)) { try Self.pool(labels: many).validate() }
        try Self.pool(labels: Array(many.prefix(97))).validate()
    }

    // GitHub's default labels of a self-hosted runner first, each label once.
    @Test func labelsARunnerAsGitHubDoes() throws {
        let pool = try Self.pool(labels: ["gpu", "ARM64", "Self-Hosted"])

        #expect(pool.runnerLabels(for: .linux) == ["self-hosted", "Linux", "ARM64", "gpu"])
        #expect(pool.runnerLabels(for: .macOS) == ["self-hosted", "macOS", "ARM64", "gpu"])
        #expect(pool.runnerLabels(for: .windows) == ["self-hosted", "Windows", "ARM64", "gpu"])
    }

    // GitHub's download steps put the runner in actions-runner, and Windows runs a batch file through cmd.exe only.
    @Test func runsGitHubsRunnerWhereItsStepsPutIt() throws {
        var pool = try Self.pool()

        #expect(pool.runnerCommand(for: .linux, user: "ci") == ["/home/ci/actions-runner/run.sh"])
        #expect(pool.runnerCommand(for: .macOS, user: "ci") == ["/Users/ci/actions-runner/run.sh"])
        #expect(pool.runnerCommand(for: .windows, user: "ci") == ["cmd.exe", "/c", #"C:\actions-runner\run.cmd"#])
        #expect(pool.runnerFolder(for: .windows, user: "ci") == #"C:\actions-runner"#)
        pool.runnerFolder = "/opt/runner/"
        #expect(pool.runnerCommand(for: .linux, user: "ci") == ["/opt/runner/run.sh"])
        #expect(CIRunnerPool.configurationVariable == "ACTIONS_RUNNER_INPUT_JITCONFIG")
    }

    @Test func aRecordRoundTrips() throws {
        let pool = try Self.pool()
        let record = CIRunnerRecord(
            pools: [pool],
            registrations: [
                CIRunnerRegistration(
                    pool: pool.name, runner: 23, github: pool.github, api: pool.api, credential: pool.credential)
            ])

        #expect(try JSONDecoder().decode(CIRunnerRecord.self, from: JSONEncoder().encode(record)) == record)
    }

    // MARK: - GitLab Runner's custom executor

    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/GitLab/\(name)", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func stageEnvironment() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: fixture("stage-environment"))
    }

    // The config stage's keys are GitLab Runner's: docs.gitlab.com/runner/executors/custom's example reads back, and
    // what OSMates prints has the same keys.
    @Test func theConfigIsGitLabRunnersShape() throws {
        let example = try JSONDecoder().decode(GitLabExecutorConfig.self, from: Self.fixture("config-example"))
        #expect(example.buildsDir == "/builds/0/group-project")
        #expect(example.buildsDirIsShared)
        #expect(example.driver == .init(name: "test driver", version: "v0.0.1"))
        #expect(example.jobEnv == ["CUSTOM_ENVIRONMENT": "example"])
        #expect(example.shell == .bash)

        let printed = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(example)) as? [String: Any])
        let documented = try #require(
            try JSONSerialization.jsonObject(with: Self.fixture("config-example")) as? [String: Any])
        #expect(Set(printed.keys) == Set(documented.keys))
        let driver = try #require(printed["driver"] as? [String: Any])
        #expect(Set(driver.keys) == ["name", "version"])
    }

    @Test func readsAStagesEnvironment() throws {
        let environment = try Self.stageEnvironment()

        let job = try GitLabJob(environment: environment)
        #expect(job.cloneName == "gitlab-48213759-11872930444")
        #expect(job.buildFailure == 1)
        #expect(job.systemFailure == 2)
        #expect(job.buildExitCodeFile == "/tmp/custom-executor1234/build-exit-code")
        let machine = try GitLabJobMachine(environment: environment)
        #expect(machine.clone == job.cloneName)
        #expect(machine.system == .linux)
        #expect(machine.buildsFolder == "/home/ci/builds")
        #expect(machine.cacheFolder == "/home/ci/cache")
        #expect(machine.scriptUser == "ci")
        #expect(try GitLabJobMachine(environment: machine.jobEnvironment) == machine)
    }

    // The job's numbers name its clone, so a variable a project could set never reaches a machine's name.
    @Test func refusesAJobThatIsNotGitLabRunners() throws {
        var environment = try Self.stageEnvironment()
        environment["CUSTOM_ENV_CI_JOB_ID"] = "1; rm -rf /"
        #expect(throws: GitLabJobError.invalid("CUSTOM_ENV_CI_JOB_ID", "1; rm -rf /")) {
            try GitLabJob(environment: environment)
        }
        environment["CUSTOM_ENV_CI_JOB_ID"] = nil
        #expect(throws: GitLabJobError.missing("CUSTOM_ENV_CI_JOB_ID")) { try GitLabJob(environment: environment) }
        var noShell = try Self.stageEnvironment()
        noShell["OSMATES_RUNNER_SHELL"] = "zsh"
        #expect(throws: GitLabJobError.invalid("OSMATES_RUNNER_SHELL", "zsh")) {
            try GitLabJobMachine(environment: noShell)
        }
    }

    // GitLab Runner's own executors feed a script to its shell's standard input.
    @Test func runsEachShellFromStandardInput() {
        #expect(GitLabShell.bash.program == ["/bin/bash", "--login"])
        #expect(GitLabShell.pwsh.program.first == "pwsh")
        #expect(GitLabShell.pwsh.program.suffix(2) == ["-Command", "-"])
        #expect(GitLabShell.standard(for: .windows) == .pwsh)
        #expect(GitLabShell.standard(for: .macOS) == .bash)
        let windows = GitLabJobMachine(
            source: "win-ci", clone: "gitlab-1-2", system: .windows, user: "ci", shell: .pwsh)
        #expect(windows.buildsFolder == #"C:\builds"#)
        #expect(windows.scriptUser == nil)
    }
}
