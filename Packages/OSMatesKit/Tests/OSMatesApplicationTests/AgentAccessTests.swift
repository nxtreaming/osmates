import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct AgentAccessTests {
    let world = AgentWorld()

    var access: AgentAccess { world.access }

    @Test func aNewClientCanDoNothing() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())

        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        #expect(ticket.url.absoluteString == "osmates://approval/\(ticket.id)")
        #expect(world.presenter.openings == 1, "no app waits for questions, so osmatesd opens it")
        let question = try await world.question(ticket)
        #expect(question.client.displayName == "“claude-code” by Anthropic PBC")
        #expect(question.client.reportedName == "Claude Code")
    }

    @Test func aMissingScopeAsksOncePerSessionAndLaterScopesJoin() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())

        let first = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        let second = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        #expect(first.id == second.id)
        guard case .grant(let grant) = try await world.question(first).subject else {
            Issue.record("A grant is asked.")
            return
        }
        #expect(grant.needed == [.observe, .input] && grant.administrator == "dat")
        #expect(grant.offered == AgentProfile.full.scopes)
    }

    // The app has shown the question: what joins comes to it again, and an Allow of what it showed is not taken.
    @Test func aScopeThatJoinsReachesAnAppThatShowedTheQuestion() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        let shown = try #require(try await access.approvals(after: nil, waiting: .zero).first)

        _ = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        let joined = try #require(try await access.approvals(after: shown.sequence, waiting: .zero).first)
        guard case .grant(let grant) = joined.subject else {
            Issue.record("A grant is asked.")
            return
        }
        #expect(joined.id == ticket.id && grant.needed == [.observe, .input])
        await #expect(throws: ServiceError.self) {
            try await access.answer(
                ticket.id, with: .allow(duration: .day, scopes: [.observe], shown: shown.sequence))
        }
        try await access.answer(
            ticket.id, with: .allow(duration: .day, scopes: [.observe, .input], shown: joined.sequence))
        try await access.authorize(.input(dev), for: session, on: dev)
    }

    @Test func allowingGrantsForTheChosenTime() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        try await access.answer(ticket.id, with: .allow(duration: .day, scopes: [.observe]))

        try await access.authorize(.observe(dev), for: session, on: dev)
        let stored = try #require(world.permissions.book?.grants.first)
        #expect(stored.scopes == [.observe] && stored.expiresAt == world.clock.now.addingTimeInterval(24 * 60 * 60))
        world.clock.advance(minutes: 24 * 60)
        await #expect(throws: ServiceError.self) { try await access.authorize(.observe(dev), for: session, on: dev) }
    }

    @Test func forThisSessionLastsUntilTheProcessExits() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
        try await access.answer(ticket.id, with: .allow(duration: .session, scopes: [.input]))
        try await access.authorize(.input(dev), for: session, on: dev)
        #expect(world.permissions.book?.grants.isEmpty == true, "a session's grant is never stored")

        world.processes.exit(500)
        try await Task.sleep(for: .milliseconds(20))
        let next = try await world.session(501)

        _ = try await world.ticket { try await access.authorize(.input(dev), for: next, on: dev) }
    }

    @Test func alwaysIsRefusedForAnUnverifiedClient() async throws {
        let session = try await world.session(client: FakeCodeIdentity.adHoc("/tmp/swiftpm-testing-helper"))
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(try await world.question(ticket).durations == [.session, .day])

        await #expect(throws: ServiceError.self) {
            try await access.answer(ticket.id, with: .allow(duration: .always, scopes: [.observe]))
        }
    }

    @Test func anUnidentifiedClientGetsOnlyTheSession() async throws {
        let session = try await world.session(client: nil)
        #expect(session.client.kind == .unidentified)
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(try await world.question(ticket).durations == [.session])
        #expect(world.permissions.book?.clients.isEmpty == true)
    }

    @Test func aRefusalIsNotAskedAgainForTenMinutes() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        try await access.answer(ticket.id, with: .deny)

        let until = world.clock.now.addingTimeInterval(10 * 60)
        world.clock.advance(minutes: 9)
        await #expect(throws: ServiceError.approvalRefused("use dev (observe)", until: until)) {
            try await access.authorize(.observe(dev), for: session, on: dev)
        }
        world.clock.advance(minutes: 1)
        let again = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(again.id != ticket.id)
    }

    // The person unticked a scope the call needed: that scope counts as refused, and the others are allowed.
    @Test func aScopeLeftOutCountsAsRefused() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        _ = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        try await access.answer(ticket.id, with: .allow(duration: .day, scopes: [.observe]))

        try await access.authorize(.observe(dev), for: session, on: dev)
        do {
            try await access.authorize(.input(dev), for: session, on: dev)
            Issue.record("A scope the person left out is given.")
        } catch ServiceError.approvalRefused {
        }
    }

    // A decline in the client only means the link was not opened: the question stays, with no refusal.
    @Test func aClientDeclineLeavesTheQuestionOpen() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        let outcome = try await access.waitForApproval(ticket.id, for: session, waiting: .milliseconds(30))

        guard case .pending = outcome else {
            Issue.record("The question stays open.")
            return
        }
        let again = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(again.id == ticket.id)
    }

    @Test func theProfileCapsGrants() async throws {
        let session = try await world.session(profile: .readOnly)
        let machine = try await world.machine()
        let dev = try await world.facts(machine)
        try await world.grant([.observe, .input, .execAdmin], on: .machine("dev"))

        try await access.authorize(.observe(dev), for: session, on: dev)
        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "typing into dev", reason: .profile(.readOnly)))
        ) {
            try await access.authorize(.input(dev), for: session, on: dev)
        }
    }

    @Test func theCreatorHasEveryScopeButHostTransfer() async throws {
        let session = try await world.session()
        let made = try await world.supervisor.createMachine(
            MachineRequest(
                name: "made", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                creator: session.client.key))
        let facts = try await world.facts(made)
        _ = try await world.ticket { try await access.authorize(.input(facts), for: session, on: facts) }

        try await world.grant([.lifecycle], on: .newMachines)

        for operation in [AgentOperation.input(facts), .snapshot(facts), .delete(facts, by: session.client.key)] {
            try await access.authorize(operation, for: session, on: facts)
        }
        _ = try await world.ticket {
            try await access.authorize(
                .copy(.toMac, on: facts, host: "/Users/dat/Downloads/a.txt", guest: "/tmp/a.txt"), for: session,
                on: facts)
        }
    }

    @Test func aCloneHasTheSourcesScopesNow() async throws {
        let session = try await world.session()
        _ = try await world.machine()
        try await world.grant([.observe, .input], on: .machine("dev"))
        let clone = try await world.supervisor.clone(
            CloneRequest(source: "dev", name: "copy", creator: session.client.key))
        let facts = try await world.facts(clone)

        try await access.authorize(.input(facts), for: session, on: facts)

        _ = try await world.person.revoke(RevokeRequest(client: "claude-code", target: .machine("dev")))
        _ = try await world.ticket { try await access.authorize(.input(facts), for: session, on: facts) }
    }

    // A trajectory run's clone lends every client what it holds on the source, as it holds it now (ADR-0203).
    @Test func aRunsCloneLendsTheSourcesAccess() async throws {
        let session = try await world.session()
        _ = try await world.machine()
        let plain = try await world.facts(world.supervisor.clone(CloneRequest(source: "dev", name: "plain")))
        let lent = try await world.facts(
            world.supervisor.clone(CloneRequest(source: "dev", name: "run-1", sharesSourceAccess: true)))
        #expect(lent.sharesOriginAccess && !plain.sharesOriginAccess)
        _ = try await world.ticket { try await access.authorize(.input(lent), for: session, on: lent) }

        try await world.grant([.observe, .input], on: .machine("dev"))
        try await access.authorize(.input(lent), for: session, on: lent)
        _ = try await world.ticket { try await access.authorize(.input(plain), for: session, on: plain) }
        #expect(try await access.permissions(machines: [lent]).creatorAccess.isEmpty)

        _ = try await world.person.revoke(RevokeRequest(client: "claude-code", target: .machine("dev")))
        _ = try await world.ticket { try await access.authorize(.input(lent), for: session, on: lent) }
    }

    @Test func revokingEndsAccessAtOnce() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.observe, .input], on: .machine("dev"), for: .always)
        try await access.authorize(.input(dev), for: session, on: dev)

        #expect(try await world.person.revoke(RevokeRequest(client: "claude-code", scopes: [.input])) == 1)

        try await access.authorize(.observe(dev), for: session, on: dev)
        _ = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
    }

    // Folders go with copies: copies allowed again reach only their own folders, and what else the grant gave stays.
    @Test func revokingCopiesTakesTheirFolders() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant(
            [.observe, .hostTransfer], on: .machine("dev"), for: .always,
            folders: [FolderAllowance(path: "/Users/dat/Downloads", readOnly: false)])

        _ = try await world.person.revoke(
            RevokeRequest(client: "claude-code", target: .machine("dev"), scopes: [.hostTransfer]))
        #expect(try await access.permissions().grants.map(\.folders) == [[]])
        try await world.grant(
            [.hostTransfer], on: .machine("dev"),
            folders: [FolderAllowance(path: "/Users/dat/Documents", readOnly: false)])

        try await access.authorize(.observe(dev), for: session, on: dev)
        try await access.authorize(
            .copy(.toMac, on: dev, host: "/Users/dat/Documents/a.txt", guest: "/tmp/a"), for: session, on: dev)
        _ = try await world.ticket {
            try await access.authorize(
                .copy(.toMac, on: dev, host: "/Users/dat/Downloads/b.txt", guest: "/tmp/b"), for: session, on: dev)
        }
    }

    @Test func aCopyAsksEachTime() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.hostTransfer], on: .machine("dev"))
        let pull = AgentOperation.copy(.toMac, on: dev, host: "/Users/dat/Downloads/new.txt", guest: "/tmp/a")

        let ticket = try await world.ticket { try await access.authorize(pull, for: session, on: dev) }

        guard case .copy(let copy) = try await world.question(ticket).subject else {
            Issue.record("The copy is asked.")
            return
        }
        #expect(copy.folder == "/Users/dat/Downloads" && copy.hostPath == "/Users/dat/Downloads/new.txt")
    }

    @Test func thisCopyOnlyIsUsedOnce() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.hostTransfer], on: .machine("dev"))
        let pull = AgentOperation.copy(.toMac, on: dev, host: "/Users/dat/Downloads/new.txt", guest: "/tmp/a")
        let ticket = try await world.ticket { try await access.authorize(pull, for: session, on: dev) }

        try await access.answer(ticket.id, with: .allow(duration: nil))

        try await access.authorize(pull, for: session, on: dev)
        let next = try await world.ticket { try await access.authorize(pull, for: session, on: dev) }
        #expect(next.id != ticket.id)
    }

    @Test func anAllowedFolderCoversCopiesInsideOnly() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let pull = AgentOperation.copy(.toMac, on: dev, host: "/Users/dat/Downloads/new.txt", guest: "/tmp/a")
        let ticket = try await world.ticket { try await access.authorize(pull, for: session, on: dev) }

        try await access.answer(ticket.id, with: .allow(duration: .day, folder: "/Users/dat/Downloads"))

        try await access.authorize(
            .copy(.toMac, on: dev, host: "/Users/dat/Downloads/later/other.txt", guest: "/tmp/b"), for: session,
            on: dev)
        _ = try await world.ticket {
            try await access.authorize(
                .copy(.toMac, on: dev, host: "/Users/dat/Documents/x.txt", guest: "/tmp/c"), for: session, on: dev)
        }
        // A folder allowed from the guest's side only lets copies leave the Mac.
        try await world.grant(
            [.hostTransfer], on: .machine("dev"),
            folders: [FolderAllowance(path: "/Users/dat/Documents", readOnly: true)])
        _ = try await world.ticket {
            try await access.authorize(
                .copy(.toMac, on: dev, host: "/Users/dat/Documents/y.txt", guest: "/tmp/d"), for: session, on: dev)
        }
    }

    @Test func sharesJoinTheGrantQuestion() async throws {
        let session = try await world.session()
        var dev = try await world.facts(world.machine())
        dev.shares = [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/dat/Projects"))]
        try await world.grant([.input], on: .machine("dev"))

        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        guard case .grant(let grant) = try await world.question(ticket).subject else {
            Issue.record("The shares are asked about.")
            return
        }
        #expect(grant.needed == [.hostTransfer] && grant.shares == dev.shares)
        try await access.answer(ticket.id, with: .allow(duration: .day, scopes: [.hostTransfer]))
        try await access.authorize(.input(dev), for: session, on: dev)
    }

    @Test func aSessionSeesOnlyItsQuestions() async throws {
        let session = try await world.session()
        let other = try await world.session(501, client: AgentWorld.codex, clientProcess: 301)
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        await #expect(throws: ServiceError.invalidInput("Question \(ticket.id) is another session's.")) {
            try await access.waitForApproval(ticket.id, for: other, waiting: .zero)
        }
    }

    @Test func questionsExpire() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }

        world.clock.advance(minutes: 10)

        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .expired)
        await #expect(throws: ServiceError.approvalExpired("use dev (observe)")) {
            try await access.authorize(.observe(dev), for: session, on: dev)
        }
        let again = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(again.id != ticket.id)
    }

    @Test func deletingAMachineDropsItsGrants() async throws {
        let machine = try await world.machine()
        try await world.grant([.observe], on: .machine("dev"), for: .always)

        try await world.supervisor.deleteMachine(named: "dev")

        #expect(world.permissions.book?.grants.isEmpty == true)
        _ = machine
    }

    @Test func endingASessionNeedsConfirmation() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.observe, .input], on: .machine("dev"), for: .always)

        try await access.sessionEnded(on: dev.id, holder: session.id, creator: nil)

        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        #expect(try await world.question(ticket).subject == .useAgain(machine: dev.id, name: "dev"))
        try await access.answer(ticket.id, with: .allow(duration: nil))
        try await access.authorize(.input(dev), for: session, on: dev)
    }

    // `osmates agents allow` answers the question it covers, after End Session too, and leaves a wider one open.
    @Test func aGrantFromTheCommandLineAnswersWhatItCovers() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())

        let asked = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
        try await world.grant([.input], on: .machine("dev"))
        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .allowed)
        #expect(try await access.permissions().questions.isEmpty)

        try await access.sessionEnded(on: dev.id, holder: session.id, creator: nil)
        let again = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await access.waitForApproval(again.id, for: session, waiting: .zero) == .allowed)
        try await access.authorize(.input(dev), for: session, on: dev)

        let wider = try await world.ticket { try await access.authorize(.snapshot(dev), for: session, on: dev) }
        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await access.waitForApproval(wider.id, for: session, waiting: .zero) == .pending(wider))
    }

    // An MCP client waits for the answer before it calls again, so a copy the folder now covers has to be answered.
    @Test func aFolderAllowedFromTheCommandLineAnswersTheCopiesInIt() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let pull = { (host: String) in AgentOperation.copy(.toMac, on: dev, host: host, guest: "/tmp/a") }
        let inside = try await world.ticket {
            try await access.authorize(pull("/Users/dat/Downloads/new.txt"), for: session, on: dev)
        }
        let outside = try await world.ticket {
            try await access.authorize(pull("/Users/dat/Documents/x.txt"), for: session, on: dev)
        }

        try await world.grant(
            [.hostTransfer], on: .machine("dev"),
            folders: [FolderAllowance(path: "/Users/dat/Downloads", readOnly: false)])

        #expect(try await access.waitForApproval(inside.id, for: session, waiting: .zero) == .allowed)
        #expect(try await access.waitForApproval(outside.id, for: session, waiting: .zero) == .pending(outside))
        try await access.authorize(pull("/Users/dat/Downloads/new.txt"), for: session, on: dev)
    }

    @Test func aReadOnlyFolderAnswersOnlyTheCopiesOutOfIt() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        world.files[file: "/Users/dat/Documents/notes.txt"] = Data("notes".utf8)
        let pull = AgentOperation.copy(.toMac, on: dev, host: "/Users/dat/Documents/y.txt", guest: "/tmp/y.txt")
        let push = AgentOperation.copy(
            .toGuest, on: dev, host: "/Users/dat/Documents/notes.txt", guest: "/tmp/notes.txt")
        let into = try await world.ticket { try await access.authorize(pull, for: session, on: dev) }
        let outOf = try await world.ticket { try await access.authorize(push, for: session, on: dev) }

        try await world.grant(
            [.hostTransfer], on: .machine("dev"),
            folders: [FolderAllowance(path: "/Users/dat/Documents", readOnly: true)])

        #expect(try await access.waitForApproval(into.id, for: session, waiting: .zero) == .pending(into))
        #expect(try await access.waitForApproval(outOf.id, for: session, waiting: .zero) == .allowed)
    }

    // What answers a question is what the client holds after the grant, not the grant alone.
    @Test func twoGrantsThatEachCoverPartOfAQuestionAnswerIt() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        _ = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        let asked = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .pending(asked))
        try await world.grant([.input], on: .machine("dev"))

        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .allowed)
    }

    @Test func aSharesQuestionIsAnsweredOnlyWithItsFolder() async throws {
        let session = try await world.session()
        var dev = try await world.facts(world.machine())
        dev.shares = [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/dat/Projects"))]
        try await world.grant([.input], on: .machine("dev"))
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        try await world.grant([.hostTransfer], on: .machine("dev"))
        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .pending(ticket))
        try await world.grant(
            [.hostTransfer], on: .machine("dev"),
            folders: [FolderAllowance(path: "/Users/dat/Projects", readOnly: false)])

        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .allowed)
        try await access.authorize(.input(dev), for: session, on: dev)
    }

    @Test func aGrantAnswersTheQuestionsOnTheMachinesTheClientMadeFromIt() async throws {
        let session = try await world.session()
        _ = try await world.machine()
        let made = try await world.facts(
            world.supervisor.createMachine(
                MachineRequest(
                    name: "made", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                    creator: session.client.key)))
        let clone = try await world.facts(
            world.supervisor.clone(CloneRequest(source: "dev", name: "copy", creator: session.client.key)))
        let onMade = try await world.ticket { try await access.authorize(.input(made), for: session, on: made) }
        let onClone = try await world.ticket { try await access.authorize(.input(clone), for: session, on: clone) }

        try await world.grant([.lifecycle], on: .newMachines)
        #expect(try await access.waitForApproval(onMade.id, for: session, waiting: .zero) == .allowed)
        #expect(try await access.waitForApproval(onClone.id, for: session, waiting: .zero) == .pending(onClone))
        try await world.grant([.input], on: .machine("dev"))

        #expect(try await access.waitForApproval(onClone.id, for: session, waiting: .zero) == .allowed)
        try await access.authorize(.input(clone), for: session, on: clone)
    }

    // After End Session only the person's answer on that machine, or a grant on it, lets the client use it again.
    @Test func aGrantElsewhereLeavesAMachineThatWaitsForThePerson() async throws {
        let session = try await world.session()
        _ = try await world.machine()
        let clone = try await world.facts(
            world.supervisor.clone(CloneRequest(source: "dev", name: "copy", creator: session.client.key)))
        let asked = try await world.ticket { try await access.authorize(.input(clone), for: session, on: clone) }
        try await access.sessionEnded(on: clone.id, holder: session.id, creator: session.client.key)

        try await world.grant([.input], on: .machine("dev"))

        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .pending(asked))
        let again = try await world.ticket { try await access.authorize(.input(clone), for: session, on: clone) }
        #expect(try await world.question(again).subject == .useAgain(machine: clone.id, name: "copy"))
    }

    // A forward asks the person each time, whatever the client holds (ADR-0084).
    @Test func aGrantLeavesAForwardQuestionOpen() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let web = PortForward(hostPort: 8080, guestPort: 80)
        try await world.grant([.network], on: .machine("dev"))
        let asked = try await world.ticket {
            try await access.authorize(.forward(dev, adding: [web]), for: session, on: dev)
        }
        #expect(
            try await world.question(asked).subject
                == .forward(ForwardQuestion(machine: dev.id, machineName: "dev", forwards: [web])))

        try await world.grant([.network], on: .machine("dev"), for: .always)

        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .pending(asked))
    }

    // A scope that joins a question while the grant's check of it waits leaves it open for the person.
    @Test func aQuestionThatGrowsWhileAGrantChecksItStaysOpen() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let asked = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        await world.store.holdListings()
        let granting = Task {
            try await access.grant(
                GrantRequest(client: session.client.key, target: .machine("dev"), scopes: [.observe], duration: .day),
                on: .machine(dev.id))
        }
        while await world.store.waitingListings == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }

        let joined = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
        await world.store.releaseListings()
        _ = try await granting.value

        #expect(joined.id == asked.id)
        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .pending(joined))
    }

    // Allow grants only what is ticked: with nothing ticked it is refused, and the question waits for an answer.
    @Test func allowingNothingIsRefused() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let run = AgentOperation.execute(GuestProcessRequest(["id"]), on: dev)
        let ticket = try await world.ticket { try await access.authorize(run, for: session, on: dev) }

        await #expect(throws: ServiceError.self) {
            try await access.answer(ticket.id, with: .allow(duration: .day, scopes: []))
        }

        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .pending(ticket))
        #expect(world.permissions.book?.grants.isEmpty ?? true)
    }

    // A machine's shares need host_transfer for everything that reaches the guest, so leaving it out holds for every
    // such call, not only the one asked.
    @Test func aRefusedShareHoldsForTenMinutes() async throws {
        let session = try await world.session()
        var dev = try await world.facts(world.machine())
        dev.shares = [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/dat/Projects"))]
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        try await access.answer(ticket.id, with: .allow(duration: .day, scopes: [.input]))

        for operation in [AgentOperation.input(dev), .readFiles(dev)] {
            do {
                try await access.authorize(operation, for: session, on: dev)
                Issue.record("\(operation.kind) goes through without the shares.")
            } catch ServiceError.approvalRefused {
            }
        }
        #expect(try await access.permissions().questions.isEmpty)
    }

    // The refusal holds every question of the client on the machine, so Don't Allow answers them all.
    @Test func dontAllowAnswersTheClientsOtherQuestionsOnTheMachine() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.hostTransfer], on: .machine("dev"))
        let pull = { (name: String) in
            AgentOperation.copy(.toMac, on: dev, host: "/Users/dat/Downloads/\(name)", guest: "/tmp/\(name)")
        }
        let first = try await world.ticket { try await access.authorize(pull("a.txt"), for: session, on: dev) }
        let second = try await world.ticket { try await access.authorize(pull("b.txt"), for: session, on: dev) }
        #expect(first.id != second.id)

        try await access.answer(first.id, with: .deny)

        #expect(try await access.waitForApproval(second.id, for: session, waiting: .zero) == .denied)
        #expect(try await access.permissions().questions.isEmpty)
    }

    // An unidentified program is never kept, yet its session's grants show under it and can be revoked.
    @Test func anUnidentifiedClientsGrantsShowAndCanBeRevoked() async throws {
        let session = try await world.session(client: nil)
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        try await access.answer(ticket.id, with: .allow(duration: .session, scopes: [.observe]))

        let permissions = try await world.person.permissions()
        #expect(permissions.clients.map(\.client.key) == [session.client.key])
        #expect(permissions.grants.map(\.clientKey) == [session.client.key])

        #expect(try await world.person.revoke(RevokeRequest(client: session.client.key)) == 1)
        _ = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
    }

    // An ad hoc program gets a new key with each build and keeps its name: its path names the build there now, a grant
    // by the name two builds share is refused, and a revocation by it takes both.
    @Test func aNameTwoBuildsShare() async throws {
        let node = "/opt/homebrew/bin/node"
        let newMachines = { (client: String) in
            GrantRequest(client: client, target: .newMachines, scopes: [.lifecycle], duration: .day)
        }
        world.identities.sign(file: node, as: FakeCodeIdentity.adHoc(node, hash: String(repeating: "1", count: 40)))
        _ = try await world.person.grant(newMachines(node))
        let current = FakeCodeIdentity.adHoc(node, hash: String(repeating: "2", count: 40))
        world.identities.sign(file: node, as: current)

        #expect(try await world.person.grant(newMachines(node)).clientKey == AgentClient(signature: current).key)
        await #expect(throws: ServiceError.self) { _ = try await world.person.grant(newMachines("node")) }
        #expect(try await world.person.revoke(RevokeRequest(client: "node")) == 2)
    }

    // What a question says to grant names the program that asked by its key, so it allows that build though the file
    // at its path was replaced or removed since (ADR-0077 point 8). A grant by the path would name another build, or
    // fail.
    @Test(arguments: [true, false]) func allowingAheadNamesTheBuildThatAsked(_ replaced: Bool) async throws {
        let node = "/opt/homebrew/bin/node"
        let session = try await world.session(
            client: FakeCodeIdentity.adHoc(node, hash: String(repeating: "1", count: 40)))
        let dev = try await world.facts(world.machine())
        let ticket = try await world.ticket { try await access.authorize(.observe(dev), for: session, on: dev) }
        if replaced {
            world.identities.sign(file: node, as: FakeCodeIdentity.adHoc(node, hash: String(repeating: "2", count: 40)))
            let byPath = try await world.person.grant(
                GrantRequest(client: node, target: .machine("dev"), scopes: [.input], duration: .day))
            #expect(byPath.clientKey != session.client.key)
        } else {
            await #expect(throws: ServiceError.self) {
                _ = try await world.person.grant(
                    GrantRequest(client: node, target: .machine("dev"), scopes: [.input], duration: .day))
            }
        }

        let requests = GrantRequest.allowing(try #require(ticket.allowAhead))
        for request in requests {
            #expect(try await world.person.grant(request).clientKey == session.client.key)
        }

        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .allowed)
        try await access.authorize(.observe(dev), for: session, on: dev)
    }

    // The grants keep each share's mode: copies into a read-only share still ask.
    @Test func allowingAheadKeepsEachSharesMode() async throws {
        let session = try await world.session()
        var dev = try await world.facts(world.machine())
        world.files.addFolder("/Users/dat/Code")
        world.files.addFolder("/Users/dat/Out")
        dev.shares = [
            SharedFolder(name: "Code", folder: URL(filePath: "/Users/dat/Code"), readOnly: true),
            SharedFolder(name: "Out", folder: URL(filePath: "/Users/dat/Out")),
        ]
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        for request in GrantRequest.allowing(try #require(ticket.allowAhead)) {
            _ = try await world.person.grant(request)
        }

        #expect(try await access.waitForApproval(ticket.id, for: session, waiting: .zero) == .allowed)
        try await access.authorize(.input(dev), for: session, on: dev)
        try await access.authorize(
            .copy(.toMac, on: dev, host: "/Users/dat/Out/a.txt", guest: "/tmp/a"), for: session, on: dev)
        let into = try await world.ticket {
            try await access.authorize(
                .copy(.toMac, on: dev, host: "/Users/dat/Code/a.txt", guest: "/tmp/a"), for: session, on: dev)
        }
        guard case .copy(let copy) = try await world.question(into).subject else {
            Issue.record("A copy into the read-only share is asked.")
            return
        }
        #expect(copy.folder == "/Users/dat/Code")
    }

    // The command-line tool's service holds the sender to the tool, and osmatesd holds the hello's process to it too
    // (ADR-0093 point 11, ADR-0143).
    @Test func theSessionProcessMustRun() async throws {
        try world.runCommandLine(700, parent: 1)

        _ = try await access.openSession(
            AgentSessionHello(processIdentifier: 700, kind: .mcp(profile: .full, reportedName: nil)))
        await #expect(throws: ServiceError.self) {
            try await access.openSession(
                AgentSessionHello(processIdentifier: 701, kind: .mcp(profile: .full, reportedName: nil)))
        }
    }

    // MARK: - Replacing a client's grants on a target, and what a creator may do (ADR-0107 points 4 and 5)

    // As the Agents window sends it: the client by its key.
    func replace(_ scopes: Set<AgentScope>, on target: GrantRequest.Target, for duration: GrantDuration = .always)
        async throws
    {
        let claude = try #require(try await access.permissions().clients.first { $0.client.name == "claude-code" })
        _ = try await world.person.grant(
            GrantRequest(
                client: claude.client.key, target: target, scopes: scopes, duration: duration, replacing: true))
    }

    @Test func aReplacingGrantTakesThePlaceOfTheClientsGrantsOnItsTarget() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        _ = try await world.machine("other")
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        try await world.grant([.input], on: .machine("dev"), for: .day)
        let ticket = try await world.ticket { try await access.authorize(.snapshot(dev), for: session, on: dev) }
        try await access.answer(ticket.id, with: .allow(duration: .session, scopes: [.snapshots]))
        try await world.grant([.observe], on: .machine("other"), for: .always)
        try await world.grant([.observe], on: .machine("dev"), to: AgentWorld.codex.executable, for: .always)
        let saves = world.permissions.saves

        try await replace([.execUser], on: .machine("dev"))

        #expect(world.permissions.saves == saves + 1, "Permissions.json is written once")
        let grants = try await access.permissions().grants
        let claude = try #require(world.permissions.book?.clients.first { $0.client.name == "claude-code" }).client
        let onDev = grants.filter { $0.clientKey == claude.key && $0.target == .machine(dev.id) }
        #expect(onDev.map(\.scopes) == [[.execUser]] && onDev.first?.duration == .always)
        #expect(grants.contains { $0.clientKey == claude.key && $0.target != .machine(dev.id) })
        #expect(grants.contains { $0.clientKey != claude.key && $0.target == .machine(dev.id) })
        _ = try await world.ticket { try await access.authorize(.snapshot(dev), for: session, on: dev) }
        _ = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
    }

    @Test func aReplacingGrantClearsTheConfirmationWait() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.observe, .input], on: .machine("dev"), for: .always)
        try await access.sessionEnded(on: dev.id, holder: session.id, creator: nil)

        try await replace([.observe], on: .machine("dev"))

        try await access.authorize(.observe(dev), for: session, on: dev)
        #expect(try await access.permissions().grants.allSatisfy { !$0.needsConfirmation })
    }

    @Test func aReplacingGrantAnswersTheQuestionsItCovers() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        let asked = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }

        try await replace([.input], on: .machine("dev"))

        #expect(try await access.waitForApproval(asked.id, for: session, waiting: .zero) == .allowed)
        #expect(try await access.permissions().questions.isEmpty)
    }

    @Test func aGrantWithoutReplacingStillAdds() async throws {
        _ = try await world.machine()
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        try await world.grant([.input], on: .machine("dev"), for: .day)
        #expect(Set(world.permissions.book?.grants.map(\.scopes) ?? []) == [[.observe], [.input]])
    }

    // The book's write fails: the stored grants and the session's stay as they were.
    @Test func aFailedWriteChangesNothing() async throws {
        let session = try await world.session()
        let dev = try await world.facts(world.machine())
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        let ticket = try await world.ticket { try await access.authorize(.input(dev), for: session, on: dev) }
        try await access.answer(ticket.id, with: .allow(duration: .session, scopes: [.input]))
        let before = try await access.permissions().grants
        world.permissions.fail("The volume is full.")

        await #expect(throws: ServiceError.self) { try await replace([.snapshots], on: .machine("dev")) }

        world.permissions.fail(nil)
        #expect(try await access.permissions().grants == before)
        try await access.authorize(.input(dev), for: session, on: dev)
    }

    @Test func creatorAccessOfAnOriginalFollowsLifecycleOnNewMachines() async throws {
        let session = try await world.session()
        let made = try await world.supervisor.createMachine(
            MachineRequest(
                name: "made", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                creator: session.client.key))
        let facts = try await world.facts(made)
        #expect(try await access.permissions(machines: [facts]).creatorAccess.map(\.scopes) == [[]])

        try await world.grant([.lifecycle], on: .newMachines)

        let access = try await world.person.permissions().creatorAccess
        #expect(
            access == [
                CreatorAccess(
                    machine: made.id, client: session.client.key,
                    scopes: Set(AgentScope.allCases).subtracting([.hostTransfer, .network, .usb]))
            ])
    }

    @Test func creatorAccessOfACloneIsWhatItMayDoOnTheOrigin() async throws {
        let session = try await world.session()
        let dev = try await world.machine()
        try await world.grant([.observe, .input], on: .machine("dev"))
        let clone = try await world.supervisor.clone(
            CloneRequest(source: "dev", name: "copy", creator: session.client.key))

        let made = try #require(try await world.person.permissions().creatorAccess.first { $0.machine == clone.id })
        #expect(made.scopes == [.observe, .input] && made.origin == dev.id && made.client == session.client.key)

        _ = try await world.person.revoke(RevokeRequest(client: "claude-code", target: .machine("dev")))
        #expect(try await world.person.permissions().creatorAccess.first { $0.machine == clone.id }?.scopes == [])
    }
}
