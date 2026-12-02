import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A pool keeps its slots filled with throwaway clones, each a just-in-time runner of GitHub's for one job, and the
// clone and the runner go on every path: a job's end, a failure, a cancel and osmatesd's restart (ADR-0184).
@Suite(.timeLimit(.minutes(1))) struct CIRunnerPoolsTests {
    let machines = FakeCIRunnerMachines(sources: [
        "debian-ci": CIRunnerSource(system: .linux, user: "ci"),
        "macos-ci": CIRunnerSource(system: .macOS, user: "ci"),
        "macos-xcode": CIRunnerSource(system: .macOS, user: "ci"),
        "win-ci": CIRunnerSource(system: .windows, user: "ci"),
    ])
    let registry = FakeGitHubRunnerRegistry()
    let keychain = FakeCredentialStore()
    let credentials: CredentialLibrary
    let edition = FakeEditionSource(.pro())
    let store = FakeCIRunnerStore()

    init() {
        credentials = CredentialLibrary(store: keychain)
    }

    func pools(store: FakeCIRunnerStore? = nil, places: CIRunnerPlaces = CIRunnerPlaces()) -> CIRunnerPools {
        CIRunnerPools(
            machines: machines, registry: registry, credentials: credentials, editions: Editions.over(edition),
            store: store ?? self.store, places: places,
            timing: CIRunnerPools.Timing(
                firstRetry: .milliseconds(20), longestRetry: .milliseconds(80), editionCheck: .milliseconds(20)))
    }

    // A fine-grained token for api.github.com, sent as GitHub's docs show it.
    func addToken(name: String = "github-runners", host: String = "api.github.com") async throws {
        _ = try await credentials.add(
            CredentialRequest(
                name: name,
                uses: [
                    CredentialUse(
                        host: try CredentialHost(parsing: host),
                        place: .header(field: "Authorization", prefix: "Bearer "))
                ]),
            value: Data("github_pat_0123456789".utf8))
    }

    static func pool(_ name: String = "linux-ci", from source: String = "debian-ci", slots: Int = 2) throws
        -> CIRunnerPool
    {
        CIRunnerPool(
            name: name, source: source, slots: slots, github: try GitHubRunnerScope(parsing: "octo-org/app"),
            credential: "github-runners", labels: ["gpu"])
    }

    // MARK: - Filling slots

    @Test func fillsEachSlotWithAJustInTimeRunner() async throws {
        try await addToken()
        machines.hold()
        let pools = pools()

        let added = try await pools.addCIRunner(try Self.pool())

        #expect(added.slots.count == 2)
        try await eventually(every: .milliseconds(5)) { machines.held == 2 }
        #expect(machines.clones.count == 2)
        #expect(registry.live.count == 2)
        let registration = try #require(registry.registrations.first)
        #expect(registration.labels == ["self-hosted", "Linux", "ARM64", "gpu"])
        #expect(registration.scope.description == "octo-org/app")
        #expect(registration.api.absoluteString == "https://api.github.com")
        #expect(registration.runnerGroup == 1)
        #expect(machines.clones.contains(registration.name), "GitHub's runner is named after its clone")
        #expect(
            registry.authorizations.allSatisfy {
                $0 == GitHubAuthorization(field: "Authorization", value: "Bearer github_pat_0123456789")
            })
        let run = try #require(machines.runs.first)
        #expect(run.process.arguments == ["/home/ci/actions-runner/run.sh"])
        #expect(run.process.user == "ci")
        #expect(run.process.workingDirectory == "/home/ci/actions-runner")
        #expect(run.process.environment[CIRunnerPool.configurationVariable]?.hasPrefix("jit-") == true)
        #expect(run.process.arguments.allSatisfy { !$0.contains("jit-") }, "never on the command line")
        let status = try #require(await pools.ciRunners().first)
        #expect(status.slots.map(\.phase) == [.running, .running])
        #expect(Set(status.slots.compactMap(\.runner)) == registry.live)
        #expect(store.record.pools == [try Self.pool()])
        #expect(Set(store.record.registrations.map(\.runner)) == registry.live)
        machines.release()
        _ = try await pools.removeCIRunner(named: "linux-ci")
    }

    @Test func aWindowsRunnerRunsThroughCmdAsLocalSystem() async throws {
        try await addToken()
        machines.hold()
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool("win", from: "win-ci", slots: 1))

        try await eventually(every: .milliseconds(5)) { machines.held == 1 }
        let run = try #require(machines.runs.first)
        #expect(run.process.arguments == ["cmd.exe", "/c", #"C:\actions-runner\run.cmd"#])
        #expect(run.process.user == nil)
        #expect(registry.registrations.first?.labels.prefix(3) == ["self-hosted", "Windows", "ARM64"])
        machines.release()
        _ = try await pools.removeCIRunner(named: "win")
    }

    // MARK: - Every path deletes the clone and the runner

    @Test func aJobsEndDeletesItsCloneAndRunnerAndTheSlotFillsAgain() async throws {
        try await addToken()
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool(slots: 1))

        try await eventually(every: .milliseconds(5)) { machines.deleted.count >= 3 }
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(machines.clones.isEmpty)
        #expect(registry.live.isEmpty)
        #expect(registry.removals.count == registry.registrations.count)
        #expect(Set(machines.deleted).count == machines.deleted.count, "a new clone for each job")
        #expect(store.record.registrations.isEmpty)
    }

    @Test func aFailedRunDeletesItsCloneAndRunnerAndTriesAgainLater() async throws {
        try await addToken()
        machines.fail(with: ServiceError.guestAgentUnavailable("the guest agent of the clone never answered"))
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool(slots: 1))

        try await eventually(every: .milliseconds(5)) { machines.deleted.count >= 2 }
        let status = try #require(await pools.ciRunners().first)
        #expect(status.lastFailure?.text.contains("never answered") == true)
        #expect(registry.live.isEmpty || registry.live.count == 1, "at most the run under way")
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(machines.clones.isEmpty)
        #expect(registry.live.isEmpty)
        #expect(store.record.registrations.isEmpty)
    }

    @Test func aRunnerThatExitsWithAFailureIsAFailedRun() async throws {
        try await addToken()
        machines.exit(with: GuestProcessState(isRunning: false, exitCode: 2))
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool(slots: 1))

        try await eventually(every: .milliseconds(5)) { await pools.ciRunners().first?.lastFailure != nil }
        #expect(await pools.ciRunners().first?.lastFailure?.text == "GitHub's runner exited with status 2")
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(machines.clones.isEmpty)
        #expect(registry.live.isEmpty)
    }

    @Test func aRegistrationGitHubRefusesMakesNoRunAndLeavesNoClone() async throws {
        try await addToken()
        registry.failRegistrations(with: GitHubRunnerError.refused(status: 403, message: "Resource not accessible"))
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool(slots: 1))

        try await eventually(every: .milliseconds(5)) { await pools.ciRunners().first?.lastFailure != nil }
        #expect(await pools.ciRunners().first?.lastFailure?.text.contains("HTTP 403") == true)
        #expect(machines.runs.isEmpty)
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(machines.clones.isEmpty)
    }

    // Removing the pool cancels the jobs under way: their clones go, then their runners, then the pool.
    @Test func removingAPoolCancelsItsRunsAndDeletesEverything() async throws {
        try await addToken()
        machines.hold()
        let pools = pools()
        _ = try await pools.addCIRunner(try Self.pool(slots: 3))
        try await eventually(every: .milliseconds(5)) { machines.held == 3 }

        let removed = try await pools.removeCIRunner(named: "linux-ci")

        #expect(removed.pool.name == "linux-ci")
        #expect(removed.slots.isEmpty)
        #expect(machines.clones.isEmpty)
        #expect(machines.deleted.count == 3)
        #expect(registry.live.isEmpty)
        #expect(store.record == CIRunnerRecord())
        #expect(await pools.ciRunners().isEmpty)
        await #expect(throws: ServiceError.self) { try await pools.removeCIRunner(named: "linux-ci") }
    }

    // osmatesd ended with runners registered: the next one removes them from GitHub before it fills the slots again.
    // Their clones were run clones, which the next osmatesd deletes (ADR-0124 point 9).
    @Test func aRestartRemovesTheRunnersLeftAndFillsTheSlotsAgain() async throws {
        try await addToken()
        let pool = try Self.pool(slots: 1)
        let left = FakeCIRunnerStore(
            CIRunnerRecord(
                pools: [pool],
                registrations: [
                    CIRunnerRegistration(
                        pool: pool.name, runner: 7, github: pool.github, api: pool.api, credential: pool.credential)
                ]))
        machines.hold()
        let pools = pools(store: left)

        await pools.start()

        #expect(registry.removals.map(\.runner).first == 7)
        #expect(registry.removals.first?.scope == pool.github)
        try await eventually(every: .milliseconds(5)) { machines.held == 1 }
        #expect(left.record.registrations.map(\.runner) == Array(registry.live))
        machines.release()
        _ = try await pools.removeCIRunner(named: pool.name)
        #expect(registry.live.isEmpty)
    }

    // A pool added while osmatesd still starts: the record is read first, so its pools stay and its runners go, and the
    // start that follows leaves the new slot's runner alone.
    @Test func aPoolAddedBeforeTheStartKeepsTheRecordAndItsRunner() async throws {
        try await addToken()
        let recorded = try Self.pool("recorded", slots: 1)
        let left = FakeCIRunnerStore(
            CIRunnerRecord(
                pools: [recorded],
                registrations: [
                    CIRunnerRegistration(
                        pool: recorded.name, runner: 7, github: recorded.github, api: recorded.api,
                        credential: recorded.credential)
                ]))
        machines.hold()
        let pools = pools(store: left)

        _ = try await pools.addCIRunner(try Self.pool(slots: 1))
        try await eventually(every: .milliseconds(5)) { machines.held == 1 }
        #expect(registry.removals.map(\.runner) == [7])
        #expect(left.record.pools.map(\.name) == ["linux-ci", "recorded"])
        let live = try #require(registry.live.first)

        await pools.start()

        try await eventually(every: .milliseconds(5)) { machines.held == 2 }
        #expect(registry.live.contains(live))
        #expect(registry.removals.map(\.runner) == [7])
        machines.release()
        for name in ["linux-ci", "recorded"] {
            _ = try await pools.removeCIRunner(named: name)
        }
        #expect(registry.live.isEmpty)
    }

    // A slot that fills again leaves the runner of another slot of its pool, which runs a job, alone.
    @Test func aSlotThatFillsAgainLeavesTheOtherSlotsRunner() async throws {
        try await addToken()
        machines.hold()
        let pools = pools()
        _ = try await pools.addCIRunner(try Self.pool(slots: 2))
        try await eventually(every: .milliseconds(5)) { machines.held == 2 }
        let first = Set(registry.live)

        machines.end(clone: try #require(machines.clones.sorted().first))

        try await eventually(every: .milliseconds(5)) { registry.registrations.count == 3 && machines.held == 2 }
        #expect(registry.removals.count == 1)
        #expect(first.intersection(registry.live).count == 1)
        machines.release()
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(registry.live.isEmpty)
    }

    // A runner GitHub can't remove now stays recorded, and goes before the pool's next run.
    @Test func aRunnerThatCannotBeRemovedYetIsTriedAgain() async throws {
        try await addToken()
        registry.failRemovals(with: GitHubRunnerError.unreachable("offline"))
        let pools = pools()
        _ = try await pools.addCIRunner(try Self.pool(slots: 1))
        try await eventually(every: .milliseconds(5)) { store.record.registrations.count >= 2 }

        registry.failRemovals(with: nil)

        try await eventually(every: .milliseconds(5)) { registry.removals.count >= 2 }
        _ = try await pools.removeCIRunner(named: "linux-ci")
        #expect(registry.live.isEmpty)
        #expect(store.record.registrations.isEmpty)
    }

    // MARK: - macOS places

    // ADR-0017: two macOS machines at once, whatever the pools.
    @Test func macOSPoolsShareTwoPlaces() async throws {
        try await addToken()
        machines.hold()
        let pools = pools()

        _ = try await pools.addCIRunner(try Self.pool("mac-a", from: "macos-ci", slots: 2))
        _ = try await pools.addCIRunner(try Self.pool("mac-b", from: "macos-xcode", slots: 2))
        _ = try await pools.addCIRunner(try Self.pool("linux", from: "debian-ci", slots: 2))

        try await eventually(every: .milliseconds(5)) { machines.held == 4 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machines.mostAtOnce(.macOS) == 2)
        #expect(machines.mostAtOnce(.linux) == 2)
        #expect(registry.registrations.count == 4, "a waiting slot registers no runner")
        let waiting = await pools.ciRunners().flatMap(\.slots).filter { $0.phase == .waiting }
        #expect(waiting.count == 2)
        #expect(waiting.allSatisfy { $0.detail?.contains("macOS places") == true })
        machines.release()
        try await eventually(every: .milliseconds(5)) { machines.deleted.count >= 6 }
        #expect(machines.mostAtOnce(.macOS) == 2)
        for name in ["mac-a", "mac-b", "linux"] {
            _ = try await pools.removeCIRunner(named: name)
        }
        #expect(machines.clones.isEmpty)
        #expect(registry.live.isEmpty)
    }

    @Test func refusesAMacOSPoolOfThreeSlots() async throws {
        try await addToken()
        let pools = pools()

        await #expect(throws: ServiceError.self) {
            try await pools.addCIRunner(try Self.pool("mac", from: "macos-ci", slots: 3))
        }
        #expect(await pools.ciRunners().isEmpty)
        #expect(store.record.pools.isEmpty)
    }

    @Test func placesGoInTheOrderSlotsAsked() async throws {
        let places = CIRunnerPlaces(macOS: 1)
        try await places.take(for: .macOS)
        try await places.take(for: .linux)
        let second = Task { try await places.take(for: .macOS) }
        let cancelled = Task { try await places.take(for: .macOS) }
        try await eventually(every: .milliseconds(5)) { await places.macOSWaiting == 2 }

        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await places.release(for: .macOS)
        try await second.value

        #expect(await places.macOSHeld == 1)
        #expect(await places.macOSWaiting == 0)
        await places.release(for: .macOS)
        #expect(await places.macOSHeld == 0)
    }

    // MARK: - Pro and the credential

    @Test func aFreeMacAddsNoPool() async throws {
        try await addToken()
        edition.set(.free(.account))
        let pools = pools()

        await #expect(throws: ServiceError.editionRequired(.ciRunners, .free(.account))) {
            try await pools.addCIRunner(try Self.pool())
        }
        #expect(store.record.pools.isEmpty)
    }

    // A lapse stops nothing that runs; the slots then wait, with their pool kept for a renewal (ADR-0164 point 9).
    @Test func aLapsedMacFillsNoSlotUntilProComesBack() async throws {
        try await addToken()
        let pool = try Self.pool(slots: 1)
        edition.set(.free(.account, lapse: .ended(on: Date(timeIntervalSince1970: 2_000_000_000))))
        let pools = pools(store: FakeCIRunnerStore(CIRunnerRecord(pools: [pool])))

        await pools.start()

        try await eventually(every: .milliseconds(5)) {
            await pools.ciRunners().first?.slots.first?.detail?.contains("needs OSMates Pro") == true
        }
        #expect(machines.runs.isEmpty)
        machines.hold()
        edition.set(.pro())
        try await eventually(every: .milliseconds(5)) { machines.held == 1 }
        machines.release()
        _ = try await pools.removeCIRunner(named: pool.name)
    }

    @Test func refusesACredentialWithoutAHeaderForTheAPI() async throws {
        try await addToken(host: "github.example.com")
        let pools = pools()

        await #expect(throws: ServiceError.self) { try await pools.addCIRunner(try Self.pool()) }
        var enterprise = try Self.pool()
        enterprise.api = try #require(URL(string: "https://github.example.com/api/v3"))
        machines.hold()
        _ = try await pools.addCIRunner(enterprise)
        try await eventually(every: .milliseconds(5)) { machines.held == 2 }
        #expect(registry.registrations.allSatisfy { $0.api == enterprise.api })
        machines.release()
        _ = try await pools.removeCIRunner(named: enterprise.name)
    }

    @Test func refusesAMissingCredentialOrSourceAndASecondPoolOfOneName() async throws {
        let pools = pools()
        await #expect(throws: ServiceError.noSuchCredential("github-runners")) {
            try await pools.addCIRunner(try Self.pool())
        }
        try await addToken()
        await #expect(throws: ServiceError.noSuchMachine("gone")) {
            try await pools.addCIRunner(try Self.pool(from: "gone"))
        }
        machines.hold()
        _ = try await pools.addCIRunner(try Self.pool(slots: 1))
        await #expect(throws: ServiceError.self) { try await pools.addCIRunner(try Self.pool(slots: 1)) }
        machines.release()
        _ = try await pools.removeCIRunner(named: "linux-ci")
    }
}
