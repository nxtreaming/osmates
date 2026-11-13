import Foundation
import Testing

@testable import OSMatesDomain

// `osmates code`: which machine an open takes or makes, what it does to it, and what `--undo` returns to (ADR-0163).
@Suite struct CodeMachineTests {
    static let folder = "/Users/dat/Projects/web shop"
    static let since = Date(timeIntervalSince1970: 1_800_000_000)
    static let sandbox = MachinePreset.agentSandbox.egress(from: .open).policy

    static func configuration(
        _ name: String, system: GuestOperatingSystem = .linux, workspace folder: String? = nil,
        image: String? = AgentTemplate.image, templateSince: Date? = nil, isEphemeral: Bool = false,
        owner: MachineOwner? = nil, egress: EgressPolicy? = nil, cpuCount: Int = 2, memorySize: UInt64 = 1 << 30,
        diskSize: UInt64 = 8 << 30
    ) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: cpuCount, memorySize: memorySize, diskSize: diskSize,
            network: nil, source: image.map { ImageSource(image: $0) }, account: GuestAccount(user: "dat"),
            isEphemeral: isEphemeral, owner: owner,
            workspace: folder.map {
                WorkspaceRecord(folder: $0, guestPath: "/home/dat/web shop", isGitWorkTree: true, files: 3, bytes: 9)
            },
            egress: egress, templateSince: templateSince)
    }

    static func listed(_ configuration: MachineConfiguration, _ state: VirtualMachineState = .stopped)
        -> ListedMachine
    {
        ListedMachine(
            status: VirtualMachineStatus(id: configuration.id, name: configuration.name, state: state),
            configuration: configuration)
    }

    static func library(_ machines: [ListedMachine], creations: [String] = []) -> LibraryListing {
        LibraryListing(
            machines: machines,
            creations: creations.map { name in
                CreationStatus(
                    creation: MachineCreation(
                        request: MachineRequest(
                            name: name, image: GuestImage.defaultID, cpuCount: 2, memorySize: 1 << 30,
                            diskSize: 8 << 30)),
                    state: .inProgress(step: .preparing, job: nil))
            })
    }

    static func plan(
        _ request: CodeRequest, _ machines: [ListedMachine], creations: [String] = [], snapshots: [SnapshotRecord] = [],
        credentials: [CredentialSummary] = []
    ) throws(CodeRefusal) -> CodeOpening {
        let found = try CodeMachine.find(for: request, in: machines)
        return try CodeOpening.plan(
            request, library: library(machines, creations: creations), found: found, snapshots: snapshots,
            credentials: credentials)
    }

    static func snapshot(_ origin: SnapshotOrigin, at seconds: TimeInterval, name: String = "s") -> SnapshotRecord {
        SnapshotRecord(
            name: name, createdAt: since + seconds, includesMemory: false, origin: origin,
            hardware: MachineHardware(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30, display: nil))
    }

    static func refusal(_ body: () throws(CodeRefusal) -> some Any) -> CodeRefusal? {
        do {
            _ = try body()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Making the machine

    @Test func aFolderNoMachineHoldsMakesALastingCloneOfTheTemplateForAgents() throws {
        let template = Self.configuration("agent-linux", templateSince: Self.since)
        let opening = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(template)])

        #expect(opening.machine == "web-shop-code" && opening.agent == .claude && opening.makesMachine)
        guard case .clone(let clone) = opening.steps.first else {
            Issue.record("The open does not clone first: \(opening.steps).")
            return
        }
        #expect(clone.source == nil, "the template for agents, which the clone job makes when there is none")
        #expect(clone.name == "web-shop-code" && !clone.isEphemeral && clone.ownerProcess == nil)
        #expect(clone.shares == [] && clone.clipboard == .off && clone.preset == nil)
        #expect(
            Array(opening.steps.dropFirst()) == [
                .size, .start, .pushWorkspace(WorkspaceRequest(folder: Self.folder)),
                .allowStartHosts([try EgressRule("platform.claude.com")]), .installHarness(.claude),
                .snapshot(.claude),
            ])
    }

    @Test func aNewMachinesNetworkIsTheAgentSandboxsFromItsFirstStart() throws {
        let open = try Self.plan(CodeRequest(folder: Self.folder), [])
        guard case .clone(let clone) = open.steps.first else {
            Issue.record("The open does not clone first.")
            return
        }
        #expect(clone.egress == MachinePreset.agentSandbox.egress(from: .open).policy)
        #expect(clone.egress?.mode == .allowlist && clone.egress?.rules.count == EgressPreset.allCases.count)

        let limited = try EgressPolicy(
            mode: .blocked, rules: [EgressRule("pypi.org"), EgressRule("host:8080"), EgressRule("192.168.1.0/24")])
        let template = Self.configuration("agent-linux", templateSince: Self.since, egress: limited)
        let fromLimited = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(template)])
        guard case .clone(let narrowed) = fromLimited.steps.first else {
            Issue.record("The open does not clone first.")
            return
        }
        #expect(narrowed.egress == EgressPolicy(mode: .blocked, rules: [try EgressRule("pypi.org")]))
    }

    @Test func aNewMachineIsNamedAfterTheFolderPastTheNamesInUse() throws {
        let taken = Self.listed(Self.configuration("web-shop-code"))
        let opening = try Self.plan(CodeRequest(folder: Self.folder), [taken], creations: ["web-shop-code-2"])
        #expect(opening.machine == "web-shop-code-3")
        #expect(CodeMachine.name(for: "/Users/dat/Ünïcode/ My_App!", avoiding: []) == "my-app-code")
        #expect(CodeMachine.name(for: "/", avoiding: []) == "linux-code")
        #expect(CodeMachine.name(for: "/x/" + String(repeating: "a", count: 80), avoiding: []).count == 59)
    }

    @Test func vmNamesTheNewMachine() throws {
        let opening = try Self.plan(CodeRequest(folder: Self.folder, machine: "agents", agent: .codex), [])
        #expect(opening.machine == "agents" && opening.agent == .codex && opening.makesMachine)
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try Self.plan(CodeRequest(folder: Self.folder, machine: "Not A Name"), [])
            } == .invalidName("Not A Name"))
    }

    @Test func aNewMachineGrowsToTheLibrarysLinuxDefaultsAndNeverShrinks() {
        #expect(CodeMachine.resources == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        let small = CodeMachine.sizing(of: Self.configuration("web-shop-code"))
        #expect(small.settings == [.cpuCount(4), .memorySize(4 << 30)] && small.diskSize == 32 << 30)
        let large = CodeMachine.sizing(
            of: Self.configuration("web-shop-code", cpuCount: 8, memorySize: 16 << 30, diskSize: 64 << 30))
        #expect(large.settings.isEmpty && large.diskSize == nil)
    }

    // MARK: - Reusing it

    @Test func theMachineHoldingTheFolderIsOpenedAgainWithoutAnotherCopy() throws {
        let machine = Self.configuration("web-shop-code", workspace: Self.folder)
        let running = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(machine, .running)])
        #expect(running.machine == "web-shop-code" && !running.makesMachine)
        #expect(running.steps == [.waitForAgent, .installHarness(.claude), .snapshot(.claude)])

        for state in [VirtualMachineState.stopped, .suspended, .failed] {
            let opening = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(machine, state)])
            #expect(opening.steps == [.start, .installHarness(.claude), .snapshot(.claude)], "\(state)")
        }
        let starting = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(machine, .starting)])
        #expect(starting.steps.first == .waitForAgent)
    }

    @Test func everyOpenTakesItsSnapshotLastOnceTheHarnessIsIn() throws {
        let holding = Self.configuration("web-shop-code", workspace: Self.folder)
        let openings = [
            try Self.plan(CodeRequest(folder: Self.folder), []),
            try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(holding, .running)]),
            try Self.plan(CodeRequest(folder: Self.folder, agent: .codex), [Self.listed(holding)]),
        ]
        for opening in openings {
            #expect(Array(opening.steps.suffix(2)) == [.installHarness(opening.agent), .snapshot(opening.agent)])
            #expect(opening.steps.filter { if case .snapshot = $0 { true } else { false } }.count == 1)
        }
    }

    @Test func anOpenWithoutAgentKeepsTheLastSessionsHarness() throws {
        let machine = Self.listed(Self.configuration("web-shop-code", workspace: Self.folder), .running)
        let snapshots = [
            Self.snapshot(.codeSession(agent: .claude, at: Self.since), at: 0),
            Self.snapshot(.codeSession(agent: .codex, at: Self.since + 60), at: 60),
            Self.snapshot(.manual, at: 120),
        ]
        #expect(try Self.plan(CodeRequest(folder: Self.folder), [machine], snapshots: snapshots).agent == .codex)
        let chosen = try Self.plan(CodeRequest(folder: Self.folder, agent: .claude), [machine], snapshots: snapshots)
        #expect(chosen.agent == .claude && chosen.steps.last == .snapshot(.claude))
        #expect(try Self.plan(CodeRequest(folder: Self.folder), [machine]).agent == .claude)
    }

    @Test func vmTakesALinuxMachineWithoutAWorkspaceAndCopiesTheFolderIn() throws {
        let dev = Self.configuration("dev", image: GuestImage.defaultID)
        let opening = try Self.plan(CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(dev, .running)])
        #expect(
            opening.steps == [
                .waitForAgent, .pushWorkspace(WorkspaceRequest(folder: Self.folder)), .installHarness(.claude),
                .snapshot(.claude),
            ])
        let byID = try Self.plan(
            CodeRequest(folder: Self.folder, machine: dev.id.description.uppercased()), [Self.listed(dev)])
        #expect(byID.machine == "dev")
    }

    @Test func machinesThatCannotHoldTheFolderAreLeftOutOfTheLookUp() throws {
        let template = Self.configuration("agent-linux", workspace: Self.folder, templateSince: Self.since)
        let sandbox = Self.configuration("scratch", workspace: Self.folder, isEphemeral: true)
        let windows = Self.configuration("win", system: .windows, workspace: Self.folder, image: nil)
        let owned = Self.configuration(
            "owned", workspace: Self.folder, owner: MachineOwner(processIdentifier: 42, startedAt: Self.since))
        let other = Self.configuration("other-code", workspace: "/Users/dat/elsewhere")
        let opening = try Self.plan(
            CodeRequest(folder: Self.folder), [template, sandbox, windows, owned, other].map { Self.listed($0) })
        #expect(opening.makesMachine && opening.machine == "web-shop-code")
    }

    // MARK: - Refusals

    @Test func refusesAMachineThatIsNoLastingLinuxMachineOfTheFolder() throws {
        let cases: [(MachineConfiguration, CodeRefusal)] = [
            (Self.configuration("win", system: .windows, image: nil), .notLinux("win")),
            (Self.configuration("base", templateSince: Self.since), .template("base")),
            (Self.configuration("scratch", isEphemeral: true), .temporary("scratch")),
            (
                Self.configuration("owned", owner: MachineOwner(processIdentifier: 42, startedAt: Self.since)),
                .owned("owned")
            ),
            (
                Self.configuration("dev", workspace: "/Users/dat/elsewhere"),
                .otherFolder(machine: "dev", folder: "/Users/dat/elsewhere")
            ),
        ]
        for (machine, refusal) in cases {
            let request = CodeRequest(folder: Self.folder, machine: machine.name)
            #expect(
                Self.refusal { () throws(CodeRefusal) in try Self.plan(request, [Self.listed(machine)]) } == refusal)
        }
        let spec = ListedMachine(status: VirtualMachineStatus(id: VirtualMachineID(), name: "spec", state: .running))
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try Self.plan(CodeRequest(folder: Self.folder, machine: "spec"), [spec])
            } == .notInLibrary("spec"))
    }

    @Test func refusesAMachineThatIsPausedOrStopping() {
        let machine = Self.configuration("web-shop-code", workspace: Self.folder)
        for state in [VirtualMachineState.paused, .stopping] {
            #expect(
                Self.refusal { () throws(CodeRefusal) in
                    try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(machine, state)])
                } == .busy("web-shop-code", state))
        }
    }

    @Test func refusesToGuessBetweenMachinesThatHoldTheFolder() {
        let first = Self.configuration("b-code", workspace: Self.folder)
        let second = Self.configuration("a-code", workspace: Self.folder)
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(first), Self.listed(second)])
            } == .severalMachines(folder: Self.folder, machines: ["a-code", "b-code"]))
    }

    // MARK: - The harness's API key

    static func credential(
        _ name: String, variable: String?, uses: [CredentialUse] = [CodingAgent.claude.apiKeyUse]
    ) -> CredentialSummary {
        CredentialSummary(CredentialDefinition(name: name, uses: uses, variable: variable, createdAt: since))
    }

    static func credentialPlan(
        _ credentials: [CredentialSummary], agent: CodingAgent = .claude, policy: EgressPolicy,
        engine: VirtualMachineEngineKind = .virtualization
    ) -> CodeCredential {
        CodeCredential.plan(for: agent, on: "dev", among: credentials, policy: policy, engine: engine)
    }

    static func grant(
        _ name: String, on machine: String = "dev", includesClones: Bool = false
    ) -> CodeCredential {
        .grant(CredentialGrantRequest(credential: name, machine: machine, includesClones: includesClones), allowing: [])
    }

    static func granted(
        _ credential: CredentialSummary, on machine: String = "dev", expiry: CredentialExpiry,
        includesClones: Bool = false, ended: CredentialGrantEnd? = nil, at date: Date = since + 60
    ) -> CredentialSummary {
        var credential = credential
        let grant = CredentialGrant(
            credential: credential.id, grantedAt: since, expiry: expiry, includesClones: includesClones, ended: ended)
        credential.grants.append(
            CredentialGrantSummary(machine: machine, machineID: VirtualMachineID(), grant: grant, at: date))
        return credential
    }

    @Test func eachHarnessesKeyGoesToItsVendorsAPIInTheHeaderItReads() throws {
        #expect(CodingAgent.claude.apiKeyUse.description == "header x-api-key on api.anthropic.com")
        #expect(CodingAgent.codex.apiKeyUse.description == "header Authorization after \"Bearer \" on api.openai.com")
        for agent in CodingAgent.allCases {
            try Credential.validate([agent.apiKeyUse])
            try Credential.validateVariable(agent.apiKeyVariable)
            try Credential.validateName(agent.credentialName)
            #expect(EgressPreset.models.rules.contains(try EgressRule(agent.apiKeyUse.host.name)))
        }
    }

    @Test func aCredentialForTheHarnessIsGrantedBeforeTheHarnessIsInstalled() throws {
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        let opening = try CodeOpening.plan(
            CodeRequest(folder: Self.folder), library: Self.library([]), found: nil, snapshots: [],
            credentials: [Self.credential("gh", variable: "GH_TOKEN"), anthropic])
        let request = CredentialGrantRequest(credential: "anthropic", machine: "web-shop-code")
        #expect(opening.credential == .grant(request, allowing: []))
        #expect(
            Array(opening.steps.dropFirst()) == [
                .size, .start, .pushWorkspace(WorkspaceRequest(folder: Self.folder)),
                .allowStartHosts([try EgressRule("platform.claude.com")]), .grantCredential(request, allowing: []),
                .installHarness(.claude), .snapshot(.claude),
            ])

        let machine = Self.configuration(
            "web-shop-code", workspace: Self.folder, egress: Self.sandbox)
        let openAI = Self.credential("work-openai", variable: "openai_api_key", uses: [CodingAgent.codex.apiKeyUse])
        let reopened = try Self.plan(
            CodeRequest(folder: Self.folder, agent: .codex), [Self.listed(machine, .running)],
            credentials: [anthropic, openAI])
        #expect(
            reopened.steps == [
                .waitForAgent,
                .grantCredential(
                    CredentialGrantRequest(credential: "work-openai", machine: "web-shop-code"), allowing: []),
                .installHarness(.codex), .snapshot(.codex),
            ])
    }

    @Test func withoutACredentialTheOpenGrantsNothingAndNamesOneToAdd() throws {
        let opening = try CodeOpening.plan(
            CodeRequest(folder: Self.folder), library: Self.library([]), found: nil, snapshots: [],
            credentials: [Self.credential("gh", variable: "GH_TOKEN", uses: [Self.use("api.github.com")])])
        #expect(opening.credential == .none(name: "anthropic"))
        #expect(!opening.steps.contains { if case .grantCredential = $0 { true } else { false } })

        let taken = [
            Self.credential("openai", variable: nil, uses: [Self.use("api.example.com")]),
            Self.credential("openai-2", variable: nil, uses: [Self.use("api.example.org")]),
        ]
        #expect(
            Self.credentialPlan(taken, agent: .codex, policy: Self.sandbox) == .none(name: "openai-3"))
    }

    @Test func addsTheAPIsHostToAnAllowlistThatLacksIt() throws {
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        let narrow = try EgressPolicy(mode: .allowlist, rules: [EgressRule("pypi.org")])
        let api = try EgressRule("api.anthropic.com")
        let request = CredentialGrantRequest(credential: "anthropic", machine: "dev")
        #expect(Self.credentialPlan([anthropic], policy: narrow) == .grant(request, allowing: [api]))

        let wildcard = try EgressPolicy(mode: .allowlist, rules: [EgressRule("*.anthropic.com")])
        #expect(Self.credentialPlan([anthropic], policy: wildcard) == Self.grant("anthropic"))

        let machine = Self.configuration("dev", image: GuestImage.defaultID, egress: narrow)
        let opening = try Self.plan(
            CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(machine)], credentials: [anthropic])
        #expect(opening.steps.contains(.grantCredential(request, allowing: [api])))

        // The template narrowed the clone's allowlist below the sandbox's: only the API's host comes back.
        let template = Self.configuration("agent-linux", templateSince: Self.since, egress: narrow)
        let made = try Self.plan(CodeRequest(folder: Self.folder), [Self.listed(template)], credentials: [anthropic])
        #expect(
            made.credential
                == .grant(CredentialGrantRequest(credential: "anthropic", machine: "web-shop-code"), allowing: [api]))
    }

    @Test func otherHostsOfTheCredentialAreNeverAdded() throws {
        let gateway = Self.use("llm.example.com")
        let wide = Self.credential(
            "anthropic", variable: "ANTHROPIC_API_KEY", uses: [CodingAgent.claude.apiKeyUse, gateway])
        #expect(
            Self.credentialPlan([wide], policy: Self.sandbox)
                == .unusable(credential: "anthropic", .refused(.hostNotAllowed(gateway.host))))
        var allowing = Self.sandbox
        allowing.rules.append(try EgressRule("llm.example.com"))
        #expect(Self.credentialPlan([wide], policy: allowing) == Self.grant("anthropic"))
    }

    @Test func grantsOnlyWhereOSMatesFiltersTheMachinesConnections() throws {
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        #expect(
            Self.credentialPlan([anthropic], policy: .open)
                == .unusable(credential: "anthropic", .refused(.unfiltered)))
        #expect(
            Self.credentialPlan([anthropic], policy: .open, engine: .hypervisor) == Self.grant("anthropic"))
        #expect(Self.credentialPlan([anthropic], policy: .blocked) == .unusable(credential: "anthropic", .blocked))
        let blocked = try EgressPolicy(mode: .blocked, rules: [EgressRule("pypi.org")])
        #expect(Self.credentialPlan([anthropic], policy: blocked) == .unusable(credential: "anthropic", .blocked))

        let open = Self.configuration("dev", image: GuestImage.defaultID, egress: .open)
        let opening = try Self.plan(
            CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(open, .running)], credentials: [anthropic])
        #expect(
            opening.steps == [
                .waitForAgent, .pushWorkspace(WorkspaceRequest(folder: Self.folder)), .installHarness(.claude),
                .snapshot(.claude),
            ])
        #expect(opening.credential == .unusable(credential: "anthropic", .refused(.unfiltered)))
    }

    @Test func aCredentialMustBeTheHarnesssByVariableAndPlace() throws {
        let bearer = CredentialUse(
            host: CredentialHost(name: "api.anthropic.com"), place: .header(field: "Authorization", prefix: "Bearer "))
        #expect(
            Self.credentialPlan(
                [Self.credential("anthropic", variable: "ANTHROPIC_API_KEY", uses: [bearer])],
                policy: Self.sandbox) == .unusable(credential: "anthropic", .notForHarness))
        let otherPort = CredentialUse(
            host: CredentialHost(name: "api.anthropic.com", port: 8443), place: CodingAgent.claude.apiKeyUse.place)
        #expect(
            Self.credentialPlan(
                [Self.credential("anthropic", variable: "ANTHROPIC_API_KEY", uses: [otherPort])],
                policy: Self.sandbox) == .unusable(credential: "anthropic", .notForHarness))

        let anyCase = CredentialUse(
            host: CredentialHost(name: "api.anthropic.com"), place: .header(field: "X-Api-Key", prefix: nil))
        #expect(
            Self.credentialPlan(
                [Self.credential("claude", variable: "ANTHROPIC_API_KEY", uses: [anyCase])],
                policy: Self.sandbox) == Self.grant("claude"))
        let lowerPrefix = CredentialUse(
            host: CredentialHost(name: "api.openai.com"), place: .header(field: "authorization", prefix: "bearer "))
        #expect(
            Self.credentialPlan(
                [Self.credential("openai", variable: "OPENAI_API_KEY", uses: [lowerPrefix])], agent: .codex,
                policy: Self.sandbox) == .unusable(credential: "openai", .notForHarness))

        #expect(
            Self.credentialPlan([Self.credential("key", variable: nil)], policy: Self.sandbox)
                == .unusable(credential: "key", .otherVariable(nil)))
        #expect(
            Self.credentialPlan([Self.credential("key", variable: "CLAUDE_KEY")], policy: Self.sandbox)
                == .unusable(credential: "key", .otherVariable("CLAUDE_KEY")))
    }

    @Test func anOpenRenewsAStandardOrEndedGrantAndKeepsItsClones() throws {
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        let standard = Self.granted(anthropic, expiry: .at(Self.since + 86_400), includesClones: true)
        #expect(
            Self.credentialPlan([standard], policy: Self.sandbox) == Self.grant("anthropic", includesClones: true))
        let ended = Self.granted(
            anthropic, expiry: .machineStop, ended: CredentialGrantEnd(at: Self.since + 30, reason: .machineStopped))
        #expect(Self.credentialPlan([ended], policy: Self.sandbox) == Self.grant("anthropic"))
        let elsewhere = Self.granted(anthropic, on: "other", expiry: .never, includesClones: true)
        #expect(Self.credentialPlan([elsewhere], policy: Self.sandbox) == Self.grant("anthropic"))
    }

    @Test func anOpenNeverChangesAGrantThePersonMadeForAnotherTime() throws {
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        let expiries: [CredentialExpiry] = [.at(Self.since + 3600), .machineStop, .never]
        for expiry in expiries {
            let made = Self.granted(anthropic, expiry: expiry, includesClones: true)
            #expect(Self.credentialPlan([made], policy: Self.sandbox) == .kept(made))
        }
        // Even where the open would add the API's host: it changes nothing for a grant it leaves.
        let narrow = try EgressPolicy(mode: .allowlist, rules: [EgressRule("pypi.org")])
        let always = Self.granted(anthropic, expiry: .never)
        #expect(Self.credentialPlan([always], policy: narrow) == .kept(always))

        var elsewhere = Self.granted(anthropic, on: "other", expiry: .at(Self.since + 600))
        elsewhere = Self.granted(elsewhere, expiry: .machineStop)
        guard case .kept(let kept) = Self.credentialPlan([elsewhere], policy: Self.sandbox) else {
            Issue.record("The grant on dev isn't kept.")
            return
        }
        #expect(kept.grants.map(\.machine) == ["dev"])

        let machine = Self.configuration(
            "dev", workspace: Self.folder, image: GuestImage.defaultID, egress: Self.sandbox)
        let opening = try Self.plan(
            CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(machine, .running)],
            credentials: [Self.granted(anthropic, expiry: .machineStop)])
        #expect(
            opening.steps == [
                .waitForAgent, .allowStartHosts([try EgressRule("platform.claude.com")]), .installHarness(.claude),
                .snapshot(.claude),
            ])
    }

    // Claude Code's first start checks platform.claude.com and exits without it, also with an API key: an open adds it
    // to an allowlist that lacks it, before the grant's plan, and leaves other networks and Codex CLI's alone.
    @Test func anOpenAllowsWhatTheHarnessReachesAtItsStart() throws {
        let platform = try EgressRule("platform.claude.com")
        let machine = Self.configuration("dev", image: GuestImage.defaultID, egress: Self.sandbox)
        let claude = try Self.plan(CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(machine, .running)])
        #expect(claude.steps.contains(.allowStartHosts([platform])))
        let codex = try Self.plan(
            CodeRequest(folder: Self.folder, machine: "dev", agent: .codex), [Self.listed(machine, .running)])
        #expect(!codex.steps.contains { if case .allowStartHosts = $0 { true } else { false } })

        var signedIn = Self.sandbox
        signedIn.rules += CodingAgent.claude.signInRules
        let wildcard = try EgressPolicy(mode: .allowlist, rules: Self.sandbox.rules + [EgressRule("*.claude.com")])
        for policy in [EgressPolicy.open, .blocked, signedIn, wildcard] {
            let other = Self.configuration("dev", image: GuestImage.defaultID, egress: policy)
            let opening = try Self.plan(
                CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(other, .running)])
            #expect(!opening.steps.contains { if case .allowStartHosts = $0 { true } else { false } }, "\(policy)")
        }

        // The grant's plan sees the allowlist with them, and still adds only the API's host.
        let narrow = try EgressPolicy(mode: .allowlist, rules: [EgressRule("pypi.org")])
        let anthropic = Self.credential("anthropic", variable: "ANTHROPIC_API_KEY")
        let narrowed = Self.configuration("dev", image: GuestImage.defaultID, egress: narrow)
        let opening = try Self.plan(
            CodeRequest(folder: Self.folder, machine: "dev"), [Self.listed(narrowed, .running)],
            credentials: [anthropic])
        #expect(
            opening.steps == [
                .waitForAgent, .pushWorkspace(WorkspaceRequest(folder: Self.folder)), .allowStartHosts([platform]),
                .grantCredential(
                    CredentialGrantRequest(credential: "anthropic", machine: "dev"),
                    allowing: [try EgressRule("api.anthropic.com")]),
                .installHarness(.claude), .snapshot(.claude),
            ])
    }

    @Test func aCredentialGrantedOnTheMachineComesBeforeAnotherWithTheVariable() throws {
        let gateway = Self.credential("gateway", variable: "ANTHROPIC_API_KEY", uses: [Self.use("llm.example.com")])
        let anthropic = Self.credential("anthropic", variable: "anthropic_api_key")
        #expect(Self.credentialPlan([gateway, anthropic], policy: Self.sandbox) == Self.grant("anthropic"))
        #expect(
            Self.credentialPlan([gateway], policy: Self.sandbox) == .unusable(credential: "gateway", .notForHarness))

        var allowing = Self.sandbox
        allowing.rules.append(try EgressRule("llm.example.com"))
        let gatewayHere = Self.granted(gateway, expiry: .at(Self.since + 86_400))
        #expect(Self.credentialPlan([anthropic, gatewayHere], policy: allowing) == Self.grant("gateway"))
        let narrow = try EgressPolicy(mode: .allowlist, rules: [EgressRule("llm.example.com")])
        #expect(Self.credentialPlan([anthropic, gatewayHere], policy: narrow) == Self.grant("gateway"))

        let endedHere = Self.granted(
            anthropic, expiry: .at(Self.since + 30), ended: CredentialGrantEnd(at: Self.since + 30, reason: .expired))
        let activeHere = Self.granted(
            Self.credential("second", variable: "ANTHROPIC_API_KEY"), expiry: .at(Self.since + 86_400))
        #expect(Self.credentialPlan([endedHere, activeHere], policy: Self.sandbox) == Self.grant("second"))
    }

    static func use(_ host: String) -> CredentialUse {
        CredentialUse(host: CredentialHost(name: host), place: .header(field: "Authorization", prefix: "Bearer "))
    }

    // MARK: - Undo

    @Test func undoReturnsToTheNewestSessionsSnapshot() throws {
        let machine = Self.listed(Self.configuration("web-shop-code", workspace: Self.folder), .running)
        let request = CodeRequest(folder: Self.folder)
        let snapshots = [
            Self.snapshot(.codeSession(agent: .claude, at: Self.since), at: 0, name: "first"),
            Self.snapshot(.codeSession(agent: .claude, at: Self.since + 60), at: 60, name: "second"),
            Self.snapshot(.manual, at: 120, name: "mine"),
            Self.snapshot(.beforeRevert(target: "second", undoing: nil), at: 180, name: "before"),
            Self.snapshot(.agent(client: "Claude Code"), at: 240, name: "agent's"),
        ]
        let found = try CodeMachine.sessionMachine(for: request, in: [machine])
        #expect(try CodeMachine.undoTarget(for: request, machine: found, snapshots: snapshots).name == "second")

        let sameSecond = [
            Self.snapshot(.codeSession(agent: .claude, at: Self.since), at: 0, name: "earlier"),
            Self.snapshot(.codeSession(agent: .codex, at: Self.since), at: 0, name: "later"),
        ]
        #expect(try CodeMachine.undoTarget(for: request, machine: found, snapshots: sameSecond).name == "later")
    }

    @Test func undoRefusesWithoutAMachineOrASession() throws {
        let request = CodeRequest(folder: Self.folder)
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try CodeMachine.undoTarget(for: request, machine: nil, snapshots: [])
            } == .noMachine(folder: Self.folder))
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try CodeMachine.undoTarget(
                    for: CodeRequest(folder: "", machine: "gone"),
                    machine: CodeMachine.sessionMachine(for: CodeRequest(folder: "", machine: "gone"), in: []),
                    snapshots: [])
            } == .unknownMachine("gone"))
        let machine = Self.listed(Self.configuration("web-shop-code", workspace: Self.folder))
        #expect(
            Self.refusal { () throws(CodeRefusal) in
                try CodeMachine.undoTarget(
                    for: request, machine: machine, snapshots: [Self.snapshot(.manual, at: 0)])
            } == .noSession("web-shop-code"))
    }

    @Test func undoWithVMTakesThatMachineWhateverItsWorkspace() throws {
        let dev = Self.listed(Self.configuration("dev", workspace: "/Users/dat/elsewhere"))
        let found = try CodeMachine.sessionMachine(for: CodeRequest(folder: "", machine: "dev"), in: [dev])
        #expect(found?.status.name == "dev")
    }

    // MARK: - The session's snapshots

    @Test func aSessionsSnapshotIsAutomaticAndNamedForItsHarness() throws {
        let origin = SnapshotOrigin.codeSession(agent: .codex, at: Self.since)
        #expect(origin.kind == .codeSession && origin.isAutomatic)
        #expect(origin.automaticName?.hasPrefix("Before Codex CLI, 2027-") == true)
        let record = Self.snapshot(origin, at: 0)
        #expect(try SnapshotRecord.decode(try record.encoded()).origin == origin)
    }

    @Test func retentionKeepsThePolicysNumberOfSessionsAndTheNewest() {
        let sessions = (0..<7).map {
            Self.snapshot(.codeSession(agent: .claude, at: Self.since + Double($0)), at: Double($0), name: "\($0)")
        }
        let policy = SnapshotPolicy(beforeReverting: true, schedule: .never, includesMemory: false, keep: 5)
        let manual = Self.snapshot(.manual, at: -10, name: "mine")
        #expect(policy.prunable(sessions + [manual]).map(\.name) == ["0", "1"])
        var kept = sessions
        kept[0].isKept = true
        #expect(policy.prunable(kept).map(\.name) == ["1"])
    }

    // MARK: - The terminal

    @Test func theTerminalRunsTheHarnessInTheWorkspaceThroughALoginShell() {
        let arguments = CodeTerminal.sshArguments(agent: .claude, guestPath: "/home/dat/web", arguments: [])
        #expect(arguments.first == "-t" && arguments.count == 2)
        #expect(
            arguments[1]
                == "exec \"$SHELL\" -l -c 'export PATH=\"$HOME/.local/bin:$PATH\"; cd '\\''/home/dat/web'\\'' && "
                + "exec claude'")
        #expect(
            CodeTerminal.command(machine: "web-code", sshArguments: ["-t", "a b"])
                == "osmates ssh web-code -- '-t' 'a b'")
    }

    @Test func aGrantedSessionsTerminalHoldsThePlaceholderAfterTheProfile() {
        let placeholder = "osm_" + String(repeating: "a", count: 32)
        let environment = CodeTerminal.environment(agent: .claude, placeholder: placeholder)
        #expect(
            environment == [
                "ANTHROPIC_API_KEY": placeholder, "NODE_EXTRA_CA_CERTS": "/etc/osmates/authority.pem",
            ])
        #expect(
            CodeTerminal.environment(agent: .codex, placeholder: placeholder).keys.sorted() == [
                "NODE_EXTRA_CA_CERTS", "OPENAI_API_KEY",
            ])
        let arguments = CodeTerminal.sshArguments(
            agent: .claude, guestPath: "/home/dat/web", arguments: [], environment: environment)
        #expect(
            arguments[1]
                == "exec \"$SHELL\" -l -c 'export PATH=\"$HOME/.local/bin:$PATH\"; export ANTHROPIC_API_KEY='\\''"
                + placeholder
                + "'\\'' NODE_EXTRA_CA_CERTS='\\''/etc/osmates/authority.pem'\\''; cd '\\''/home/dat/web'\\'' "
                + "&& exec claude'")
    }

    // A key the person kept in ~/.profile before stays out of the harness's environment.
    @Test(.timeLimit(.minutes(1))) func theHarnessGetsThePlaceholderOverAKeyInTheProfile() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "code-terminal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = home.appending(path: "shop")
        let bin = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("export PROFILE_READ=yes ANTHROPIC_API_KEY=sk-ant-kept-in-the-profile\n".utf8)
            .write(to: home.appending(path: ".profile"))
        let harness = bin.appending(path: "claude")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$PROFILE_READ\" \"$ANTHROPIC_API_KEY\" \"$NODE_EXTRA_CA_CERTS\"\n".utf8)
            .write(to: harness)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: harness.path)

        let placeholder = "osm_" + String(repeating: "b", count: 32)
        let remote = CodeTerminal.sshArguments(
            agent: .claude, guestPath: workspace.path, arguments: [],
            environment: CodeTerminal.environment(agent: .claude, placeholder: placeholder))[1]
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", remote]
        shell.environment = ["HOME": home.path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()

        #expect(shell.terminationStatus == 0)
        #expect(
            printed.split(separator: "\n").suffix(3) == ["yes", Substring(placeholder), "/etc/osmates/authority.pem"])
        #expect(!printed.contains("sk-ant-kept-in-the-profile"))
    }

    // The remote command as sshd hands it to the account's shell, with a folder and arguments that need quoting.
    @Test(.timeLimit(.minutes(1))) func theRemoteShellGetsTheFolderAndArgumentsAsGiven() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "code-terminal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = home.appending(path: "it's a \"repo\" $HOME")
        let bin = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let harness = bin.appending(path: "codex")
        try Data("#!/bin/sh\npwd\nfor a in \"$@\"; do printf '[%s]\\n' \"$a\"; done\n".utf8).write(to: harness)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: harness.path)

        let remote = CodeTerminal.sshArguments(
            agent: .codex, guestPath: workspace.path, arguments: ["--model", "o 3", "it's", "$PATH", "*"])[1]
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", remote]
        shell.environment = ["HOME": home.path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()

        #expect(shell.terminationStatus == 0)
        let lines = printed.split(separator: "\n").map(String.init)
        #expect(
            lines.last(where: { !$0.hasPrefix("[") }).map { URL(filePath: $0).lastPathComponent }
                == "it's a \"repo\" $HOME")
        #expect(Array(lines.suffix(5)) == ["[--model]", "[o 3]", "[it's]", "[$PATH]", "[*]"])
    }

    // MARK: - The harness

    @Test func installsEachHarnessFromItsVendorsNpmPackageWithoutSudo() {
        #expect(
            CodingAgent.claude.package == "@anthropic-ai/claude-code" && CodingAgent.codex.package == "@openai/codex")
        for agent in CodingAgent.allCases {
            let script = agent.accountScript
            #expect(script.contains("npm config set prefix \"$HOME/.local\""))
            #expect(script.contains("npm install --global --no-fund --no-audit \(agent.package)"))
            #expect(script.contains("if [ ! -x \"$HOME/.local/bin/\(agent.command)\" ]; then"))
            #expect(!script.contains("sudo"))
        }
        let install = "install --no-install-recommends nodejs npm git ca-certificates"
        #expect(CodingAgent.systemScript.contains("apt-get -q -y -o DPkg::Lock::Timeout=300 \(install)"))
        #expect(CodingAgent.systemScript.contains("apt-get -q -o DPkg::Lock::Timeout=300 update"))
        #expect(EgressPreset.packages.rules.contains(try! EgressRule("registry.npmjs.org")))
        #expect(EgressPreset.packages.rules.contains(try! EgressRule("deb.debian.org")))
    }
}
