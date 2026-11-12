import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// GitLab Runner's custom executor stages against the environment GitLab Runner gives each one (ADR-0184): config names
// the clone and folders, prepare makes and starts it, run feeds a script to the shell, cleanup deletes it.
@Suite(.timeLimit(.minutes(1))) struct GitLabExecutorTests {
    let machines = FakeGitLabJobMachines(sources: [
        "debian-ci": CIRunnerSource(system: .linux, user: "ci"),
        "macos-ci": CIRunnerSource(system: .macOS, user: "ci"),
        "win-ci": CIRunnerSource(system: .windows, user: "ci"),
    ])
    let edition = FakeEditionSource(.pro())

    var executor: GitLabExecutor {
        GitLabExecutor(machines: machines, editions: Editions.over(edition), version: "0.9.0")
    }

    // As GitLab Runner 19 sets them for each stage: the job's variables under CUSTOM_ENV_ and the statuses to exit with.
    static let gitLab: [String: String] = [
        "BUILD_FAILURE_EXIT_CODE": "1", "SYSTEM_FAILURE_EXIT_CODE": "2",
        "BUILD_EXIT_CODE_FILE": "/tmp/custom-executor1234/build-exit-code",
        "JOB_RESPONSE_FILE": "/tmp/custom-executor1234/response.json", "CUSTOM_ENV_CI": "true",
        "CUSTOM_ENV_CI_JOB_ID": "11872930444", "CUSTOM_ENV_CI_RUNNER_ID": "48213759",
        "CUSTOM_ENV_CI_PROJECT_PATH_SLUG": "group-project",
    ]

    // The later stages' environment: GitLab Runner adds the config stage's job_env.
    func stages(from source: String = "debian-ci") async throws -> [String: String] {
        let config = try await executor.config(source: source, shell: nil, environment: Self.gitLab)
        return Self.gitLab.merging(config.jobEnv) { _, given in given }
    }

    @Test func configNamesTheJobsCloneFoldersAndShell() async throws {
        let config = try await executor.config(source: "debian-ci", shell: nil, environment: Self.gitLab)

        #expect(config.hostname == "gitlab-48213759-11872930444")
        #expect(config.buildsDir == "/home/ci/builds")
        #expect(config.cacheDir == "/home/ci/cache")
        #expect(!config.buildsDirIsShared)
        #expect(config.shell == .bash)
        #expect(config.driver == .init(name: "OSMates", version: "0.9.0"))
        #expect(config.jobEnv["OSMATES_RUNNER_CLONE"] == "gitlab-48213759-11872930444")
        #expect(config.jobEnv["OSMATES_RUNNER_SOURCE"] == "debian-ci")
        let windows = try await executor.config(source: "win-ci", shell: nil, environment: Self.gitLab)
        #expect(windows.shell == .pwsh)
        #expect(windows.buildsDir == #"C:\builds"#)
        let powershell = try await executor.config(source: "win-ci", shell: .powershell, environment: Self.gitLab)
        #expect(powershell.shell == .powershell)
        #expect(machines.clones.isEmpty, "config makes nothing")
    }

    @Test func configRefusesAnEnvironmentGitLabRunnerNeverGives() async throws {
        var environment = Self.gitLab
        environment["CUSTOM_ENV_CI_JOB_ID"] = "../dev"
        await #expect(throws: ServiceError.self) {
            try await executor.config(source: "debian-ci", shell: nil, environment: environment)
        }
        await #expect(throws: ServiceError.noSuchMachine("gone")) {
            try await executor.config(source: "gone", shell: nil, environment: Self.gitLab)
        }
    }

    // The clone ends with GitLab Runner's process, so a GitLab Runner that dies before cleanup leaves none.
    @Test func prepareClonesForGitLabRunnersProcessAndStartsTheClone() async throws {
        let environment = try await stages()

        try await executor.prepare(environment: environment, owner: 4242) { _ in }

        #expect(
            machines.clones == [
                FakeGitLabJobMachines.Clone(source: "debian-ci", name: "gitlab-48213759-11872930444", owner: 4242)
            ])
        #expect(machines.started == ["gitlab-48213759-11872930444"])
    }

    // GitLab Runner tries prepare again after a system failure: the clone the last try left goes first.
    @Test func prepareAgainDeletesTheCloneALastTryLeft() async throws {
        let environment = try await stages()
        machines.leave("gitlab-48213759-11872930444")

        try await executor.prepare(environment: environment, owner: 4242) { _ in }

        #expect(machines.deleted == ["gitlab-48213759-11872930444"])
        #expect(machines.started == ["gitlab-48213759-11872930444"])
    }

    @Test func prepareNeedsPro() async throws {
        let environment = try await stages()
        edition.set(.free(.account))

        await #expect(throws: ServiceError.editionRequired(.ciRunners, .free(.account))) {
            try await executor.prepare(environment: environment, owner: 4242) { _ in }
        }
        #expect(machines.clones.isEmpty)
    }

    @Test func runFeedsTheScriptToTheShellAsTheAccount() async throws {
        let environment = try await stages()
        try await executor.prepare(environment: environment, owner: 4242) { _ in }
        machines.exit(with: GuestProcessState(isRunning: false, exitCode: 0), writing: Data("ok\n".utf8))
        let script = Data("#!/usr/bin/env bash\necho ok\n".utf8)
        let written = Locked(Data())

        let outcome = await executor.run(script: script, stage: "build_script", environment: environment) { _, data in
            written.withLock { $0.append(data) }
        }

        #expect(outcome == .succeeded)
        #expect(outcome.status == 0)
        let ran = try #require(machines.scripts.first)
        #expect(ran.machine == "gitlab-48213759-11872930444")
        #expect(ran.input == script)
        #expect(ran.process.arguments == ["/bin/bash", "--login"])
        #expect(ran.process.user == "ci")
        #expect(ran.process.takesInput)
        #expect(ran.process.workingDirectory == "/home/ci")
        #expect(written.value == Data("ok\n".utf8))
    }

    @Test func aWindowsJobsScriptsRunInPowerShellAsLocalSystem() async throws {
        let environment = try await stages(from: "win-ci")
        try await executor.prepare(environment: environment, owner: 4242) { _ in }

        _ = await executor.run(script: Data("Write-Output ok".utf8), stage: "build_script", environment: environment) {
            _, _ in
        }

        let ran = try #require(machines.scripts.first)
        #expect(ran.process.arguments.first == "pwsh")
        #expect(ran.process.arguments.suffix(2) == ["-Command", "-"])
        #expect(ran.process.user == nil)
    }

    // A failed script is the job's failure, with its own status for `allow_failure: exit_codes`.
    @Test func aFailedScriptIsABuildFailure() async throws {
        let environment = try await stages()
        try await executor.prepare(environment: environment, owner: 4242) { _ in }
        machines.exit(with: GuestProcessState(isRunning: false, exitCode: 42))

        let outcome = await executor.run(script: Data("exit 42".utf8), stage: "step_script", environment: environment) {
            _, _ in
        }

        #expect(
            outcome
                == .buildFailure(status: 1, scriptStatus: 42, file: "/tmp/custom-executor1234/build-exit-code"))
        machines.exit(with: GuestProcessState(isRunning: false, signal: 9))
        let killed = await executor.run(script: Data(), stage: "step_script", environment: environment) { _, _ in }
        #expect(killed == .buildFailure(status: 1, scriptStatus: 137, file: "/tmp/custom-executor1234/build-exit-code"))
    }

    // A failure of the Mac or the guest has GitLab Runner try again, never blames the job's script.
    @Test func aRunThatFailsOnTheMacIsASystemFailure() async throws {
        let environment = try await stages()
        try await executor.prepare(environment: environment, owner: 4242) { _ in }
        machines.failRuns(with: ServiceError.guestAgentUnavailable("its guest agent does not answer"))

        let outcome = await executor.run(script: Data(), stage: "get_sources", environment: environment) { _, _ in }

        guard case .systemFailure(let status, let reason) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(status == 2)
        #expect(reason.hasPrefix("get_sources could not run in gitlab-48213759-11872930444"))
        let lost = await executor.run(script: Data(), stage: "get_sources", environment: Self.gitLab) { _, _ in }
        #expect(lost.status == 2, "without the config stage's job_env")
    }

    // Cleanup runs after a failure and a cancel too, and its result changes nothing for the job.
    @Test func cleanupDeletesTheCloneOnEveryPath() async throws {
        let environment = try await stages()
        try await executor.prepare(environment: environment, owner: 4242) { _ in }

        #expect(await executor.cleanup(environment: environment) == "Deleted gitlab-48213759-11872930444.")
        #expect(machines.machines.isEmpty)
        #expect(await executor.cleanup(environment: environment) == "gitlab-48213759-11872930444 was gone already.")
        #expect(await executor.cleanup(environment: Self.gitLab).hasPrefix("Nothing to delete"))

        let failed = try await stages()
        machines.failStarts(with: ServiceError.controlFailed("the clone did not start"))
        await #expect(throws: ServiceError.self) {
            try await executor.prepare(environment: failed, owner: 4242) { _ in }
        }
        #expect(machines.machines == ["gitlab-48213759-11872930444"], "made before its start failed")
        #expect(await executor.cleanup(environment: failed) == "Deleted gitlab-48213759-11872930444.")
        #expect(machines.machines.isEmpty)
    }

    @Test func aStageWithoutGitLabsStatusesExitsOne() {
        #expect(GitLabExecutor.systemFailure(in: [:]) == 1)
        #expect(GitLabExecutor.systemFailure(in: ["SYSTEM_FAILURE_EXIT_CODE": "2"]) == 2)
        #expect(GitLabExecutor.systemFailure(in: ["SYSTEM_FAILURE_EXIT_CODE": "0"]) == 1)
    }
}
