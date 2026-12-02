import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Network, Sharing, Snapshots and Agents panes' rules: one field a change, selections that go with their rows, and
// checks that refuse blank text.
extension MachineSettingsModelTests {
    func share(_ name: String, at path: String, readOnly: Bool = false) -> SharedFolder {
        SharedFolder(name: name, folder: URL(filePath: path), readOnly: readOnly)
    }

    // The restart that applies an allowlist follows only a policy osmatesd took. A stopped machine's restart is
    // refused at once, which shows that it was asked.
    @Test func aRestartFollowsOnlyAPolicyOsmatesdTook() async throws {
        let (model, traced) = try await tracedModel(try await machine())

        traced.changeRefusal = .invalidInput("the policy did not change")
        await model.limitNetwork(restarting: true)
        #expect(model.error(of: .egress) != nil && model.egress.policy.mode == .open)
        #expect(count("restartMachine", in: traced) == 0, "no restart after a refused policy")

        traced.changeRefusal = nil
        await model.limitNetwork(restarting: true)
        #expect(model.error(of: .egress) == nil && model.egress.policy.mode == .allowlist)
        #expect(count("restartMachine", in: traced) == 1)
        #expect(model.error(of: .restart) != nil, "osmatesd restarts only a running machine")
    }

    // Restart Later takes the allowlist and restarts nothing.
    @Test func restartLaterOnlyLimits() async throws {
        let (model, traced) = try await tracedModel(try await machine())

        await model.limitNetwork(restarting: false)

        #expect(model.egress.policy.mode == .allowlist && count("restartMachine", in: traced) == 0)
        #expect(traced.changes == [.egress(.mode(.allowlist))])
    }

    // An allowlist another client set while the question was open needs no write, and its run still waits for the
    // restart the person chose (ADR-0086 decision 6).
    @Test func aRestartStillFollowsAnAllowlistSetElsewhere() async throws {
        let machine = try await machine()
        try await run(machine)
        let (model, traced) = try await tracedModel(machine)
        #expect(model.asksBeforeLimiting(to: .allowlist))
        _ = try await supervisor.change(.egress(.mode(.allowlist)), of: machine.name)
        _ = await model.load()
        #expect(model.egress.policy.mode == .allowlist && model.egress.restartNeeded)

        let restart = Task { await model.limitNetwork(restarting: true) }
        try await eventually(timeout: .seconds(3)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(9)
        await restart.value

        #expect(traced.changes.isEmpty, "the policy is in place")
        #expect(count("restartMachine", in: traced) == 1 && model.error(of: .restart) == nil)
    }

    // Once the run took the allowlist, a late answer restarts nothing.
    @Test func aRestartWaitsOnlyForADetachedRun() async throws {
        let machine = try await machine()
        try await run(machine)
        let (model, traced) = try await tracedModel(machine)
        _ = try await supervisor.change(.egress(.mode(.allowlist)), of: machine.name)
        control.egressRun = EgressStatus(
            policy: EgressPolicy(mode: .allowlist), path: .filtered, run: .filtered, pathFollowsPolicy: true)
        _ = await model.load()

        await model.limitNetwork(restarting: true)

        #expect(traced.changes.isEmpty && count("restartMachine", in: traced) == 0)
    }

    // Spaces are no destination; a typed one is trimmed, one the policy has says so, and an unreadable one
    // says why.
    @Test func aDestinationIsTrimmedTextItCanRead() async throws {
        var machine = try await machine()
        machine.egress = EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")])
        try await store.update(machine)
        let model = try await model(machine)

        #expect(model.checkDestination("") == .blank && model.checkDestination("   ") == .blank)
        #expect(model.checkDestination("  github.com  ") == .rule(try EgressRule("github.com")))
        #expect(model.checkDestination("example.com") == .allowed(try EgressRule("example.com")))
        #expect(model.checkDestination("example.com:99999") == .refused(.badPorts("99999")))
    }

    // Spaces are no name, and a name another machine holds with the other kind says so before osmatesd
    // refuses it.
    @Test func aNetworkNameIsTrimmedAndNotTakenByTheOtherKind() async throws {
        let web = try await machine("web")
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: web.name)
        let model = try await model(try await machine())

        #expect(model.checkNetworkName("", mode: .shared) == .blank)
        #expect(model.checkNetworkName("  \n ", mode: .shared) == .blank)
        #expect(model.checkNetworkName("  build  ", mode: .shared) == .name("build"))
        #expect(model.checkNetworkName("lab", mode: .shared) == .taken(.hostOnly))
        #expect(model.checkNetworkName("lab", mode: .hostOnly) == .name("lab"), "joining it is fine")
    }

    // The table's selection is the rules themselves, and a rule removed elsewhere leaves it.
    @Test func aRuleRemovedElsewhereLeavesTheSelection() async throws {
        var machine = try await machine()
        let first = try EgressRule("example.com")
        let second = try EgressRule("10.0.0.0/8")
        machine.egress = EgressPolicy(mode: .allowlist, rules: [first, second])
        try await store.update(machine)
        let model = try await model(machine)

        model.ruleSelection = [first, second]
        #expect(model.selectedRules == [first, second])
        _ = try await supervisor.change(.egress(.remove([first])), of: machine.name)
        _ = await model.load()
        #expect(model.ruleSelection == [second] && model.selectedRules == [second])

        await model.remove(model.selectedRules)
        #expect(model.ruleSelection.isEmpty && model.egressRules.isEmpty)
        #expect(try await library.machine(named: machine.name).egress?.rules.isEmpty ?? true)
    }

    // Remove takes the selected share, and the selection goes with it, as it goes with a share removed
    // elsewhere.
    @Test func theShareSelectionGoesWithItsShare() async throws {
        var machine = try await machine()
        machine.shares = [share("src", at: "/Users/alex/src"), share("docs", at: "/Users/alex/Documents")]
        try await store.update(machine)
        let model = try await model(machine)

        model.shareSelection = model.shares[0].id
        #expect(model.selectedShare?.share.name == "src")
        await model.removeSelectedShare()
        #expect(model.shareSelection == nil && model.selectedShare == nil)
        #expect(try await library.machine(named: machine.name).shares.map(\.name) == ["docs"])

        model.shareSelection = model.shares[0].id
        _ = try await supervisor.change(.unshare(name: "docs"), of: machine.name)
        _ = await model.load()
        #expect(model.shareSelection == nil && model.selectedShare == nil, "removed elsewhere")
    }

    // A writable share whose folder holds a repository says so under its row; a read-only one does not (ADR-0168).
    @Test func warnsOfAWritableShareThatHoldsARepository() async throws {
        let files = FakeShareFiles()
        files.write(".git/HEAD", "ref: refs/heads/main\n", in: "/Users/alex/src")
        files.write("notes.txt", "x", in: "/Users/alex/notes")
        let watch = ShareWatch(target: SupervisorShareWatchTarget(supervisor: supervisor), files: files)
        await supervisor.watchShares(with: watch)
        let machine = try await machine()
        let model = try await model(machine)

        await model.addShare(folder: URL(filePath: "/Users/alex/src"))
        await model.addShare(folder: URL(filePath: "/Users/alex/notes"))
        try await eventually(timeout: .seconds(3)) {
            model.shares.count == 2 && !model.shares.contains(where: \.isApplying)
        }
        #expect(model.shares.map(\.holdsRepository) == [true, false])

        await model.setReadOnly(true, of: "src")
        try await eventually(timeout: .seconds(3)) {
            model.shares.first?.share.readOnly == true && model.shares.first?.isApplying == false
        }
        #expect(model.shares.map(\.holdsRepository) == [false, false])
    }

    // Another folder under a removed share's name is another row, which the selection does not take.
    @Test func anotherFolderUnderTheSameNameIsAnotherRow() async throws {
        var machine = try await machine()
        machine.shares = [share("src", at: "/Users/alex/src")]
        try await store.update(machine)
        let model = try await model(machine)
        model.shareSelection = model.shares[0].id

        var replaced = machine
        replaced.shares = [share("src", at: "/Users/alex/other")]
        try await store.update(replaced)
        _ = await model.load()

        #expect(model.shares.map(\.share.folder.path) == ["/Users/alex/other"])
        #expect(model.shareSelection == nil)
    }

    // Read Only sends only the flag, so a folder changed elsewhere since the window read it stays.
    @Test func readOnlySendsOnlyTheFlag() async throws {
        var machine = try await machine()
        machine.shares = [share("src", at: "/Users/alex/src")]
        try await store.update(machine)
        let (model, traced) = try await tracedModel(machine)
        var moved = machine
        moved.shares = [share("src", at: "/Users/alex/moved")]
        try await store.update(moved)

        await model.setReadOnly(true, of: "src")

        #expect(traced.changes == [.shareReadOnly(name: "src", readOnly: true)])
        let stored = try await library.machine(named: machine.name).shares
        #expect(stored.map(\.folder.path) == ["/Users/alex/moved"] && stored.first?.readOnly == true)
        #expect(model.shares.first?.share.readOnly == true && model.error(of: .share("src")) == nil)
    }

    // A running machine's worker switches the flag and keeps the share's folder.
    @Test func aRunningMachineTakesReadOnlyLive() async throws {
        let machine = try await machine()
        try await run(machine)
        let model = try await model(machine)
        await model.addShare(folder: URL(filePath: "/Users/alex/src"))

        await model.setReadOnly(true, of: "src")

        #expect(
            control.appliedChanges == [
                .share(share("src", at: "/Users/alex/src")), .shareReadOnly(name: "src", readOnly: true),
            ])
        #expect(model.shares.map(\.share) == [share("src", at: "/Users/alex/src", readOnly: true)])
    }

    // Each control sends its own field, so a field changed elsewhere since the window read the policy stays.
    @Test func eachPolicyControlSendsItsOwnField() async throws {
        let machine = try await machine()
        let (model, traced) = try await tracedModel(machine)
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(schedule: .daily)), of: machine.name)

        await model.setIncludesMemory(true)
        await model.setBeforeReverting(false)
        await model.setKeep(7)

        #expect(
            traced.changes == [
                .snapshotPolicy(SnapshotPolicyEdit(includesMemory: true)),
                .snapshotPolicy(SnapshotPolicyEdit(beforeReverting: false)),
                .snapshotPolicy(SnapshotPolicyEdit(keep: 7)),
            ])
        let stored = try await library.machine(named: machine.name).snapshotPolicy
        #expect(stored == SnapshotPolicy(beforeReverting: false, schedule: .daily, includesMemory: true, keep: 7))
        #expect(model.policy == stored)

        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(keep: 9)), of: machine.name)
        await model.setSchedule(.hourly)
        #expect(traced.changes.last == .snapshotPolicy(SnapshotPolicyEdit(schedule: .hourly)))
        let scheduled = try await library.machine(named: machine.name).snapshotPolicy
        #expect(scheduled == SnapshotPolicy(beforeReverting: false, schedule: .hourly, includesMemory: true, keep: 9))
        #expect(model.policy == scheduled)
        await model.setSchedule(.hourly)
        #expect(traced.changes.count == 4, "the same value sends nothing")
    }

    // The question about a lower keep holds only the keep, and its answer sends only that.
    @Test func theKeepQuestionSendsOnlyTheKeep() async throws {
        let machine = try await machine()
        for _ in 0..<3 {
            _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        }
        let (model, traced) = try await tracedModel(machine)

        await model.setKeep(1)
        let confirmation = try #require(model.keepConfirmation)
        #expect(confirmation == MachineSettingsModel.KeepConfirmation(keep: 1, deletes: 2))
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(schedule: .daily)), of: machine.name)
        model.keepConfirmation = nil
        await model.confirmKeep(confirmation)

        #expect(traced.changes == [.snapshotPolicy(SnapshotPolicyEdit(keep: 1))])
        let stored = try await library.machine(named: machine.name).snapshotPolicy
        #expect(stored.keep == 1 && stored.schedule == .daily)
        #expect(try await supervisor.snapshots(of: machine.name, includingReclaimableBytes: false).count == 1)
    }

    // Recordings that can't be read say so and turn Show Recordings off; none yet is no reason to.
    @Test func recordingsThatCannotBeReadSaySo() async throws {
        let machine = try await machine()
        let store = FakeRecordingStore()
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            recordings: RecordingReader(store: store))
        #expect(await model.load())
        #expect(model.recordingCount == 0 && model.recordingsProblem == nil)

        store.failListing("the recordings folder is unreadable")
        await model.refreshRecordings()
        #expect(model.recordingCount == nil && model.recordingsProblem != nil)

        store.failListing(nil)
        await model.refreshRecordings()
        #expect(model.recordingCount == 0 && model.recordingsProblem == nil)
    }
}
