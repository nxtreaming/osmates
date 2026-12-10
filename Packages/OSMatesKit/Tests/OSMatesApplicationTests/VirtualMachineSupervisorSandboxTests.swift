import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// An agent sandbox: its network from its first start, what osmatesd refuses it, and the guest's screen settings
// (ADR-0082 point 12).
extension VirtualMachineSupervisorTests {
    static let sandboxRules = try! ["github.com", "tcp host:5432", "10.0.0.0/8", "140.82.112.0/20"].map {
        try EgressRule($0)
    }

    func sandbox(of source: String = "dev", egress: EgressPolicy? = nil, in supervisor: VirtualMachineSupervisor)
        async throws -> MachineConfiguration
    {
        try await supervisor.clone(
            CloneRequest(source: source, name: "\(source)-sandbox", preset: .agentSandbox, egress: egress))
    }

    func screenStarts() -> [String] {
        control.guest.journal.filter {
            $0.hasPrefix("start \(WindowsGuestTool.powerShell.path)") || $0.hasPrefix("start /usr/bin/pmset")
                || $0.hasPrefix("start /bin/sh")
        }
    }

    static func started(_ command: GuestCommand) -> String {
        "start " + command.arguments.joined(separator: " ")
    }

    func screenNotKeptOn(_ id: VirtualMachineID, in supervisor: VirtualMachineSupervisor) async throws -> [String] {
        Self.notKept(try await events(of: id, in: supervisor))
    }

    static func notKept(_ kinds: [VirtualMachineEvent.Kind]) -> [String] {
        kinds.compactMap { if case .screenNotKeptOn(let reason) = $0 { reason } else { nil } }
    }

    // The screen's scripts end in tasks of their own: looked at again at each of the machine's events, never on a
    // timer, until the test's time limit.
    func untilEvents(
        of id: VirtualMachineID, in supervisor: VirtualMachineSupervisor,
        sourceLocation: SourceLocation = #_sourceLocation, _ holds: ([VirtualMachineEvent.Kind]) -> Bool
    ) async throws {
        var events = try await supervisor.events(after: nil, of: id.description, waiting: .zero)
        while !Task.isCancelled, !holds(events.map(\.kind)) {
            events += try await supervisor.events(
                after: events.last?.sequence ?? 0, of: id.description, waiting: .seconds(30))
        }
        try #require(holds(events.map(\.kind)), sourceLocation: sourceLocation)
    }

    @Test func aSandboxOfAnOpenMachineReachesOnlyThePresets() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)

        let sandbox = try await sandbox(in: supervisor)

        #expect(sandbox.isEphemeral && sandbox.clipboard == .off && sandbox.shares.isEmpty)
        #expect(sandbox.preset == .agentSandbox && sandbox.recording == .on)
        #expect(sandbox.egress == EgressPolicy(mode: .allowlist, rules: AgentSandboxRules.presets))
        #expect(library.spec(for: sandbox).egressPolicy.isFiltering, "filtered from its first start")
    }

    @Test func aSandboxKeepsALimitedSourcesRulesButNotTheMacsNorALocalNetworks() async throws {
        let supervisor = makeSupervisor()
        var source = try await libraryMachine(supervisor)
        source.egress = EgressPolicy(mode: .allowlist, rules: Self.sandboxRules)
        try await store.update(source)

        let sandbox = try await sandbox(in: supervisor)

        #expect(sandbox.egress == EgressPolicy(mode: .allowlist, rules: [Self.sandboxRules[0], Self.sandboxRules[3]]))
        source.egress = EgressPolicy(mode: .blocked, rules: Self.sandboxRules)
        try await store.update(source)
        let blocked = try await supervisor.clone(
            CloneRequest(source: "dev", name: "blocked", preset: .agentSandbox))
        #expect(blocked.egress == EgressPolicy(mode: .blocked, rules: [Self.sandboxRules[0], Self.sandboxRules[3]]))
    }

    @Test func aSandboxTakesThePersonsPolicyButNeverAnOpenOne() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)

        await #expect(throws: ServiceError.agentSandbox(machine: "dev-sandbox", refused: .openNetwork)) {
            _ = try await sandbox(egress: .open, in: supervisor)
        }
        let mine = EgressPolicy(mode: .allowlist, rules: [Self.sandboxRules[1]])
        #expect(try await sandbox(egress: mine, in: supervisor).egress == mine)
        #expect(await store.configurations.values.filter { $0.preset == .agentSandbox }.count == 1)
    }

    // Stopped or running, whoever asks: nothing reaches the worker or config.json.
    @Test func aSandboxRefusesAClipboardAShareAndAnOpenNetwork() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let sandbox = try await sandbox(in: supervisor)
        let share = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))
        let refused: [(MachineSettingChange, SandboxRefusal)] = [
            (.clipboard(.both), .clipboard), (.share(share), .share), (.egress(.mode(.open)), .openNetwork),
            (.egress(.replace(.open)), .openNetwork),
        ]

        for running in [false, true] {
            if running { try await run(sandbox, in: supervisor) }
            for (change, refusal) in refused {
                await #expect(throws: ServiceError.agentSandbox(machine: sandbox.name, refused: refusal)) {
                    _ = try await supervisor.change(change, of: sandbox.name)
                }
            }
            #expect(control.appliedChanges.isEmpty)
            let stored = try #require(await store.configurations[sandbox.id])
            #expect(stored.clipboard == .off && stored.shares.isEmpty && stored.egressPolicy.mode == .allowlist)
        }
    }

    // Stopped or running: the drop is refused in the worker while it is off (ADR-0243 point 3).
    @Test func aWindowsSandboxHasDragAndDropOffForGood() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        #expect(sandbox.dragAndDrop == false)
        #expect(library.spec(for: sandbox).dragAndDrop == false)

        for running in [false, true] {
            if running { try await run(sandbox, in: supervisor, worker: 11) }
            await #expect(throws: ServiceError.agentSandbox(machine: sandbox.name, refused: .dragAndDrop)) {
                _ = try await supervisor.change(.dragAndDrop(true), of: sandbox.name)
            }
            #expect(control.appliedChanges.isEmpty)
            #expect(try #require(await store.configurations[sandbox.id]).dragAndDrop == false)
        }
        let plain = try await supervisor.clone(CloneRequest(source: "win", name: "win-copy"))
        #expect(plain.dragAndDrop == nil, "a plain clone keeps its source's")
    }

    @Test func aSandboxTakesRulesAndBlocked() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let sandbox = try await sandbox(in: supervisor)

        _ = try await supervisor.change(.egress(.allow([Self.sandboxRules[1]])), of: sandbox.name)
        _ = try await supervisor.change(.egress(.mode(.blocked)), of: sandbox.name)
        _ = try await supervisor.change(.clipboard(.off), of: sandbox.name)

        let stored = try #require(await store.configurations[sandbox.id])
        #expect(
            stored.egress == EgressPolicy(mode: .blocked, rules: AgentSandboxRules.presets + [Self.sandboxRules[1]]))
    }

    // Once a run: the machine's as LocalSystem at the agent's first answer, the account's on its desktop when it signs
    // in. The next answer runs nothing.
    @Test func aWindowsSandboxKeepsItsScreenOnOnce() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        try await run(sandbox, in: supervisor, worker: 11)

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { $0.contains(.screenKeptOn(account: nil)) }
        control.guest.signIn("me")
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { $0.contains(.screenKeptOn(account: "me")) }
        let expected =
            try
            (SandboxScreen.machineCommands(for: .windows) + SandboxScreen.accountCommands(for: .windows, user: "me"))
            .map(Self.started)
        #expect(screenStarts() == expected)
        let account = try #require(control.guest.commands.last)
        #expect(account.runsOnDesktop && account.user == "me")

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(screenStarts() == expected)
    }

    // A source whose machine inactivity limit and screen saver policy lock it: both are said, the account's is tried
    // again at the next answer, and the machine's only once Windows started again, the account's once it signed in
    // again.
    @Test func aWindowsSourceThatLocksWhenIdleIsSaidAndTriedAgainAfterARestart() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        try await run(sandbox, in: supervisor, worker: 11)
        let limit = "the machine inactivity limit locks Windows after 900 s until it next starts"
        let policy = "a Group Policy turns the screen saver on"
        control.guest.responder = { command in
            command.runsOnDesktop
                ? GuestCommandResult(exitCode: 1, standardError: Data(policy.utf8))
                : GuestCommandResult(exitCode: SandboxScreen.restartCode, standardError: Data(limit.utf8))
        }
        control.guest.signIn("me")
        let machine = try #require(SandboxScreen.machineCommands(for: .windows).first.map(Self.started))
        let account = try #require(
            try SandboxScreen.accountCommands(for: .windows, user: "me").first.map(Self.started))

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { Self.notKept($0).count == 2 }
        #expect(
            Set(try await screenNotKeptOn(sandbox.id, in: supervisor)) == [
                "powershell.exe exited with 3010: \(limit)", "powershell.exe exited with 1: \(policy)",
            ])

        // The account's script runs again and fails again before Windows restarts; the machine's waits for that.
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { Self.notKept($0).count == 3 }
        #expect(screenStarts().filter { $0 == account }.count == 2)
        #expect(screenStarts().filter { $0 == machine }.count == 1, "Windows has not started again")

        control.guest.responder = nil
        try await supervisor.record(.restarted(inARow: nil), for: sandbox.id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) {
            $0.contains(.screenKeptOn(account: nil)) && $0.contains(.screenKeptOn(account: "me"))
        }
        #expect(screenStarts().filter { $0 == machine }.count == 2)
    }

    // Windows restarts while the account's script runs, and the account signs in again before that script ends: the
    // sign-in runs the script again once the first fails, rather than waiting for the agent's next answer.
    @Test func aSignInWhileTheAccountsScriptRunsRunsItAgainOnceItFails() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        try await run(sandbox, in: supervisor, worker: 11)
        let policy = "a Group Policy turns the screen saver on"
        let held = FakeGate()
        held.hold()
        let (scriptsStarted, scriptStarts) = AsyncStream<Void>.makeStream()
        control.guest.responder = { command in
            guard command.runsOnDesktop else { return GuestCommandResult(exitCode: 0) }
            scriptStarts.yield()
            try? await held.pass()
            return GuestCommandResult(exitCode: 1, standardError: Data(policy.utf8))
        }
        control.guest.signIn("me")
        let account = try #require(
            try SandboxScreen.accountCommands(for: .windows, user: "me").first.map(Self.started))
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        var started = scriptsStarted.makeAsyncIterator()
        _ = await started.next()

        try await supervisor.record(.restarted(inARow: nil), for: sandbox.id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        control.guest.responder = nil
        held.release()

        try await untilEvents(of: sandbox.id, in: supervisor) { $0.contains(.screenKeptOn(account: "me")) }
        #expect(try await screenNotKeptOn(sandbox.id, in: supervisor) == ["powershell.exe exited with 1: \(policy)"])
        #expect(screenStarts().filter { $0 == account }.count == 2)
    }

    // A restarted Windows shows its login screen before its account signs in again, after its agent's answer: that
    // answer runs nothing on the account's desktop, and the next sign-in does.
    @Test func aRestartedSandboxWaitsForItsAccountToSignInAgain() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        try await run(sandbox, in: supervisor, worker: 11)
        let policy = "a Group Policy turns the screen saver on"
        control.guest.responder = { command in
            command.runsOnDesktop
                ? GuestCommandResult(exitCode: 1, standardError: Data(policy.utf8)) : GuestCommandResult(exitCode: 0)
        }
        control.guest.signIn("me")
        let account = try #require(
            try SandboxScreen.accountCommands(for: .windows, user: "me").first.map(Self.started))

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { Self.notKept($0).count == 1 }
        control.guest.responder = nil
        try await supervisor.record(.restarted(inARow: nil), for: sandbox.id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.loginScreen, for: sandbox.id)
        try await Task.sleep(for: .milliseconds(100))

        #expect(screenStarts().filter { $0 == account }.count == 1, "nothing on the login screen")
        #expect(try await screenNotKeptOn(sandbox.id, in: supervisor) == ["powershell.exe exited with 1: \(policy)"])
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await untilEvents(of: sandbox.id, in: supervisor) { $0.contains(.screenKeptOn(account: "me")) }
        #expect(screenStarts().filter { $0 == account }.count == 2)
    }

    @Test func aMacOSSandboxTurnsSleepAndItsAccountsScreenSaverOff() async throws {
        let supervisor = makeSupervisor()
        var machine = try await macOSMachine()
        machine.isEphemeral = true
        machine.preset = .agentSandbox
        try await store.update(machine)
        try await run(machine, in: supervisor, worker: 11)

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) { $0.contains(.screenKeptOn(account: nil)) }
        try await supervisor.record(.signedIn(user: "me"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) { $0.contains(.screenKeptOn(account: "me")) }

        let account = try #require(try SandboxScreen.accountCommands(for: .macOS, user: "me").first)
        #expect(
            screenStarts() == [
                "start /usr/bin/pmset -a displaysleep 0 sleep 0", "start " + account.arguments.joined(separator: " "),
            ])
    }

    // The runner says nothing new of an account that stays signed in while its agent connects again.
    @Test func aMacOSAccountsSettingThatFailedIsTriedAgainWhenItsAgentConnectsAgain() async throws {
        let supervisor = makeSupervisor()
        var machine = try await macOSMachine()
        machine.isEphemeral = true
        machine.preset = .agentSandbox
        try await store.update(machine)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.responder = { command in
            command.arguments.first == "/bin/sh"
                ? GuestCommandResult(exitCode: 1, standardError: Data("Could not write domain".utf8))
                : GuestCommandResult(exitCode: 0)
        }

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await supervisor.record(.signedIn(user: "me"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) {
            Self.notKept($0) == ["sh exited with 1: Could not write domain"]
        }
        control.guest.responder = nil
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) { $0.contains(.screenKeptOn(account: "me")) }

        #expect(screenStarts().filter { $0.hasPrefix("start /bin/sh") }.count == 2)
        #expect(screenStarts().filter { $0.hasPrefix("start /usr/bin/pmset") }.count == 1)
    }

    // Signed out, nobody's settings are tried again.
    @Test func aLoginScreenEndsTheAccountsTries() async throws {
        let supervisor = makeSupervisor()
        var machine = try await macOSMachine()
        machine.preset = .agentSandbox
        try await store.update(machine)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.responder = { command in
            GuestCommandResult(exitCode: command.arguments.first == "/bin/sh" ? 1 : 0)
        }

        try await supervisor.record(.signedIn(user: "me"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) { Self.notKept($0).count == 1 }
        try await supervisor.record(.loginScreen, for: machine.id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await untilEvents(of: machine.id, in: supervisor) { $0.contains(.screenKeptOn(account: nil)) }
        try await Task.sleep(for: .milliseconds(100))

        #expect(screenStarts().filter { $0.hasPrefix("start /bin/sh") }.count == 1)
    }

    // A name the guest gives that OSMates would not pass on is said, and never run.
    @Test func aMacOSSandboxRunsNothingForAnAccountItCannotName() async throws {
        let supervisor = makeSupervisor()
        var machine = try await macOSMachine()
        machine.preset = .agentSandbox
        try await store.update(machine)
        try await run(machine, in: supervisor, worker: 11)

        try await supervisor.record(.signedIn(user: "Jane Doe"), for: machine.id)

        let notKept = try await events(of: machine.id, in: supervisor).contains {
            if case .screenNotKeptOn = $0 { true } else { false }
        }
        #expect(notKept)
        #expect(screenStarts().isEmpty)
    }

    // The library's Linux desktops ship without a locker (ADR-0136, ADR-0156).
    @Test func aLinuxSandboxRunsNothing() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let sandbox = try await sandbox(in: supervisor)
        try await run(sandbox, in: supervisor)

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
        try await supervisor.record(.signedIn(user: "me"), for: sandbox.id)
        try await Task.sleep(for: .milliseconds(100))

        #expect(screenStarts().isEmpty)
        #expect(!(try await events(of: sandbox.id, in: supervisor)).contains(.screenKeptOn(account: nil)))
    }

    @Test func aPlainCloneKeepsItsGuestsSettings() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "win", name: "win-copy", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 11)

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: clone.id)
        try await Task.sleep(for: .milliseconds(100))

        #expect(screenStarts().isEmpty)
    }

    @Test func aScreenSettingThatFailsIsSaidAndTriedAgain() async throws {
        let supervisor = makeSupervisor()
        _ = try await windowsMachine(supervisor)
        let sandbox = try await sandbox(of: "win", in: supervisor)
        try await run(sandbox, in: supervisor, worker: 11)
        control.guest.refuseToStart(WindowsGuestTool.powerShell.path, because: "The program is not there.")

        try await eventually {
            try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: sandbox.id)
            return screenStarts().count >= 2
        }
        let kinds = try await events(of: sandbox.id, in: supervisor)
        #expect(kinds.contains { if case .screenNotKeptOn = $0 { true } else { false } })
        #expect(!kinds.contains(.screenKeptOn(account: nil)))
    }
}

enum AgentSandboxRules {
    static let presets = EgressPreset.allCases.map { preset in
        try! EgressRule(transport: nil, destination: .preset(preset))
    }
}
