import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing
import UniformTypeIdentifiers

// The Welcome window's pages, Finish Updating with the library's pending view, and Collect Diagnostics, over fakes.
// The window's title bar and glass, the sheets' presentation, the library's toolbar and the save panel do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct OnboardingScreenshots {
    let screenshots = Screenshots()

    // MARK: - Welcome

    // Page 1, with no agent app and with one, which makes Both the default.
    @Test func welcomeStart() async throws {
        let fixture = WelcomeFixture()
        let desktop = fixture.journey()
        await desktop.begin()
        try await shootWelcome(fixture, desktop, "start-desktop")

        let found = WelcomeFixture()
        found.clients.install("claude-code", name: "Claude Code")
        let both = found.journey()
        await both.begin()
        try #require(both.goal == .both)
        try await shootWelcome(found, both, "start-both-agent-found")
    }

    // Page 2: asking, waiting for Login Items, macOS's failure, a copy without its service, and on from Help.
    @Test func welcomeService() async throws {
        let answers: [(String, LaunchAgentError?)] = [
            ("service-asking", nil), ("service-approval", .requiresApproval),
            ("service-failed", .failed("The operation couldn’t be completed. Operation not permitted")),
            ("service-missing", .missingFromApp),
        ]
        for (state, answer) in answers {
            let fixture = WelcomeFixture(service: .notRegistered)
            let journey = fixture.journey()
            await journey.begin()
            await journey.primary()
            if let answer {
                if answer == .requiresApproval {
                    fixture.control.requireApproval()
                } else {
                    fixture.control.answer(answer)
                }
                await journey.primary()
            }
            try #require(journey.page == .service)
            try await shootWelcome(fixture, journey, state)
        }

        let help = WelcomeFixture()
        let journey = help.journey(.help)
        await journey.begin()
        await journey.primary()
        try #require(journey.page == .service && journey.service.isDone)
        try await shootWelcome(help, journey, "service-on-help")
    }

    // Page 3 for each goal and system, and what stops a creation before it starts.
    @Test func welcomeMachine() async throws {
        let choices: [(String, WelcomeGoal, String?)] = [
            ("machine-desktop-ubuntu", .desktop, MachineTemplate.ubuntuDesktopID),
            ("machine-desktop-fedora", .desktop, MachineTemplate.fedoraWorkstationISOID),
            ("machine-desktop-windows-no-iso", .desktop, "windows"),
            ("machine-desktop-macos", .desktop, RestoreImage.catalogID),
            ("machine-both-debian", .both, "debian-13-desktop"),
            ("machine-agents", .agents, nil),
        ]
        for (state, goal, choice) in choices {
            let fixture = WelcomeFixture()
            let journey = fixture.journey()
            await fixture.toTheMachinePage(journey, goal: goal)
            if let choice, let offer = journey.machine.offers.first(where: { $0.template.id == choice }) {
                await journey.machine.choose(offer)
            }
            try #require(journey.machine.phase == .choosing, "\(state): \(journey.machine.phase)")
            try await shootWelcome(fixture, journey, state)
        }

        let floor = WelcomeFixture(host: .fakeOnTheFloor)
        let older = floor.journey()
        await floor.toTheMachinePage(older, goal: .desktop)
        await older.machine.choose(try #require(older.machine.offers.first { $0.id == RestoreImage.catalogID }))
        try await shootWelcome(floor, older, "machine-desktop-macos-on-26-4")

        let silent = WelcomeFixture()
        silent.restoreImages.refuseLatest("The network is down.")
        let unanswered = silent.journey()
        await silent.toTheMachinePage(unanswered, goal: .desktop)
        await unanswered.machine.choose(
            try #require(unanswered.machine.offers.first { $0.id == RestoreImage.catalogID }))
        try #require(unanswered.machine.appleDidNotAnswer)
        try await shootWelcome(silent, unanswered, "machine-desktop-macos-apple-no-answer")

        let full = WelcomeFixture()
        await full.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        let refused = full.journey()
        await full.toTheMachinePage(refused, goal: .agents)
        await refused.primary()
        guard case .refused = refused.machine.phase else {
            Issue.record("\(refused.machine.phase)")
            return
        }
        try await shootWelcome(full, refused, "machine-refused-room")

        let none = WelcomeFixture(
            host: HostCapacity(
                processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                virtualizationIsSupported: false))
        let unavailable = none.journey()
        await none.toTheMachinePage(unavailable, goal: .desktop)
        try await shootWelcome(none, unavailable, "machine-unavailable")

        let library = WelcomeFixture()
        _ = try await library.supervisor.createMachine(
            MachineRequest(name: "ubuntu", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let help = library.journey(.help)
        await help.begin()
        await help.primary()
        await help.primary()
        try #require(help.page == .machine && help.machine.inLibrary == ["ubuntu"])
        try await shootWelcome(library, help, "machine-another-from-help")
    }

    // osmatesd registered and silent: the systems loading, then 20 seconds of the welcome's clock later.
    @Test func welcomeMachineNotAnswering() async throws {
        let fixture = WelcomeFixture()
        fixture.service.statusScript = .fails(ServiceError.launchFailed("osmatesd"))
        let journey = fixture.journey()
        let beginning = Task { await journey.begin() }
        try await eventually(timeout: .seconds(5)) { fixture.clock.sleepers == 1 }
        fixture.clock.advance(by: .seconds(20))
        await beginning.value
        let moving = Task { _ = await journey.primary() }
        try await eventually(timeout: .seconds(5)) { fixture.clock.sleepers == 1 }
        try #require(journey.page == .machine && journey.machine.phase == .loading, "\(journey.machine.phase)")
        try await shootWelcome(fixture, journey, "machine-loading")
        fixture.clock.advance(by: .seconds(20))
        await moving.value
        guard case .notAnswering = journey.machine.phase else {
            Issue.record("\(journey.machine.phase)")
            return
        }
        try await shootWelcome(fixture, journey, "machine-not-answering")
    }

    // The creations on the bar from page 4 on, and on the last page at full width.
    @Test func welcomeCreations() async throws {
        let single = WelcomeFixture()
        single.follow()
        defer { single.stop() }
        await single.holdDownloads(at: .downloading(received: 312 << 20, total: 928 << 20))
        let account = single.journey(account: single.account(), reports: single.reports(beta: true))
        await single.toTheMachinePage(account, goal: .desktop)
        single.typePassword(account)
        await account.primary()
        try await eventually(timeout: .seconds(5)) { Self.downloading(account) }
        try #require(account.page == .account)
        try await shootWelcome(single, account, "account-asking")
        await account.secondary()
        try #require(account.page == .reports)
        try await shootWelcome(single, account, "reports-beta", beta: true)
        await account.primary()
        try #require(account.page == .finish)
        try await shootWelcome(single, account, "finish-creating")
        await single.releaseDownloads()

        let both = WelcomeFixture()
        both.follow()
        defer { both.stop() }
        both.clients.install("claude-code", name: "Claude Code")
        both.clients.install("codex", name: "Codex")
        both.clients.install("xcode", name: "Xcode", application: URL(filePath: "/Applications/Xcode.app"))
        await both.holdDownloads(at: .downloading(received: 120 << 20, total: 303 << 20))
        let two = both.journey(account: both.account())
        await both.toTheMachinePage(two, goal: .both)
        await two.machine.choose(try #require(two.machine.offers.first { $0.id == "debian-13-desktop" }))
        both.typePassword(two)
        await two.primary()
        try await eventually(timeout: .seconds(5)) { Self.downloading(two) && two.machine.creations.count == 2 }
        try #require(two.page == .account)
        try await shootWelcome(both, two, "account-two-creations")
        await two.secondary()
        try #require(two.page == .agents)
        try await shootWelcome(both, two, "agents-found")
        await two.agents.connect(try #require(two.agents.found.first))
        await two.agents.apps.apply()
        try await shootWelcome(both, two, "agents-connected")
        await two.primary()
        try #require(two.page == .finish && two.tryIt != nil)
        try await shootWelcome(both, two, "finish-both-try-it")
        await both.releaseDownloads()

        let agents = WelcomeFixture()
        agents.follow()
        defer { agents.stop() }
        await agents.holdDownloads(at: .settingUpTemplate)
        let template = agents.journey()
        await agents.toTheMachinePage(template, goal: .agents)
        await template.primary()
        try await eventually(timeout: .seconds(5)) { template.machine.creations.first?.isUnderWay == true }
        if template.page == .agents {
            await template.secondary()
        }
        try #require(template.page == .finish && template.finish == .agentsCreating)
        try await shootWelcome(agents, template, "finish-agents")
        await agents.releaseDownloads()
    }

    // Sign-in's answers: Pro with early access, Free with the account's Macs all in use, and a failure.
    @Test func welcomeAccount() async throws {
        let answers: [(String, FakeAccountService, FakeWebAuthentication.Answer?)] = [
            ("account-signed-in-pro", FakeAccountService(signedInEntitlement: .pro(updatesFrom: "1.0.0")), nil),
            (
                "account-signed-in-free-macs-full",
                FakeAccountService(
                    signedInEntitlement: .free(.account, lapse: .macLimit(holders: ["Studio", "Attic", "Mac mini"]))),
                nil
            ),
            ("account-failed", FakeAccountService(), .failure(.failed("The page didn’t open."))),
        ]
        for (state, fake, answer) in answers {
            let fixture = WelcomeFixture()
            let journey = fixture.journey(account: fixture.account(fake, answer: answer))
            await journey.begin()
            await journey.primary()
            await journey.secondary()
            try #require(journey.page == .account)
            await journey.primary()
            try await shootWelcome(fixture, journey, state)
        }

        let open = WelcomeFixture()
        let signing = open.journey(account: open.account(answer: .open))
        await signing.begin()
        await signing.primary()
        await signing.secondary()
        try #require(signing.page == .account)
        let signIn = Task { _ = await signing.primary() }
        try await eventually(timeout: .seconds(5)) { signing.account?.state == .signingIn }
        try await shootWelcome(open, signing, "account-signing-in")
        signing.account?.model.cancelSignIn()
        await signIn.value
    }

    // A person who passed the old welcome: machines and the service on, so sign-in is the first page left, Back off.
    @Test func welcomeReturningTester() async throws {
        let fixture = WelcomeFixture()
        _ = try await fixture.supervisor.createMachine(
            MachineRequest(name: "ubuntu", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let journey = fixture.journey(account: fixture.account(), reports: fixture.reports())
        await journey.begin()
        try #require(journey.pages == [.account, .reports, .finish], "\(journey.pages)")
        try #require(journey.page == .account && !journey.buttons.canGoBack)
        try await shootWelcome(fixture, journey, "account-returning-tester")
    }

    // Reports in a release build with both switches on; agents with none found.
    @Test func welcomeReportsAndAgents() async throws {
        let fixture = WelcomeFixture()
        let reports = fixture.reports()
        await reports.setCrashReports(true)
        await reports.setUsageStatistics(true)
        let journey = fixture.journey(reports: reports)
        await journey.begin()
        await journey.primary()
        await journey.secondary()
        try #require(journey.page == .reports)
        try await shootWelcome(fixture, journey, "reports-release-both-on")

        let none = WelcomeFixture()
        let agents = none.journey()
        await agents.begin()
        agents.goal = .agents
        await agents.primary()
        await agents.secondary()
        try #require(agents.page == .agents && agents.agents.found.isEmpty)
        try await shootWelcome(none, agents, "agents-none-found")
    }

    // The last page: ready, nothing made, and a creation that stopped.
    @Test func welcomeFinish() async throws {
        let ready = WelcomeFixture()
        ready.follow()
        defer { ready.stop() }
        let made = ready.journey()
        await ready.toTheMachinePage(made, goal: .desktop)
        let creator = try #require(ready.library.makeCreator(defaultUser: "alex", availableKeys: []))
        creator.choose(id: "debian-13")
        await creator.estimateNow()
        let job = try #require(await creator.create())
        await made.machine.adopt(job, from: creator)
        try await eventually(timeout: .seconds(5)) { made.machine.creations.first?.state == .ready }
        await made.primary()
        guard case .ready = made.finish, made.page == .finish else {
            Issue.record("\(made.page): \(made.finish)")
            return
        }
        try await shootWelcome(ready, made, "finish-ready")

        let later = WelcomeFixture()
        let nothing = later.journey()
        await later.toTheMachinePage(nothing, goal: .desktop)
        await nothing.secondary()
        try #require(nothing.page == .finish && nothing.finish == .noMachine)
        try await shootWelcome(later, nothing, "finish-no-machine")

        let stopped = WelcomeFixture()
        stopped.follow()
        defer { stopped.stop() }
        await stopped.images.setFailure(URLError(.networkConnectionLost))
        let failing = stopped.journey()
        await stopped.toTheMachinePage(failing, goal: .agents)
        await failing.primary()
        try await eventually(timeout: .seconds(5)) {
            if case .failed = failing.machine.creations.first?.state { true } else { false }
        }
        if failing.page == .agents {
            await failing.secondary()
        }
        try #require(failing.page == .finish)
        try await shootWelcome(stopped, failing, "finish-failed")
        await failing.showFirstMachine()
        try #require(failing.page == .machine)
        try await shootWelcome(stopped, failing, "machine-failed")
    }

    // An agent's question while the last page shows, with Answer…, above the prompt to try.
    @Test func welcomeFinishQuestion() async throws {
        let fixture = WelcomeFixture()
        fixture.clients.install("codex", name: "Codex", connected: true)
        let journey = fixture.journey(questions: try await fixture.questions([PermissionsFixtures.useWindows]))
        await journey.begin()
        journey.goal = .agents
        await journey.primary()
        try #require(journey.page == .machine)
        await journey.secondary()
        if journey.page == .agents {
            await journey.primary()
        }
        try #require(journey.page == .finish && journey.agents.question != nil && journey.tryIt != nil)
        try await shootWelcome(fixture, journey, "finish-question")
    }

    // Both, with the desktop ready while the template for agents still downloads: the last page keeps both lines.
    @Test func welcomeFinishReadyWhileTheAgentsTemplateCreates() async throws {
        let fixture = WelcomeFixture()
        fixture.follow()
        defer { fixture.stop() }
        let journey = fixture.journey()
        await fixture.toTheMachinePage(journey, goal: .both)
        let creator = try #require(fixture.library.makeCreator(defaultUser: "alex", availableKeys: []))
        creator.choose(id: "ubuntu-26.04")
        await creator.estimateNow()
        let job = try #require(await creator.create())
        try await eventually(timeout: .seconds(5)) {
            fixture.library.items.contains { $0.name == job.machine && !$0.isCreation }
        }
        await fixture.holdDownloads(at: .downloading(received: 90 << 20, total: 303 << 20))
        await journey.machine.adopt(job, from: creator)
        try await eventually(timeout: .seconds(5)) {
            journey.machine.creations.count == 2 && journey.machine.creations.first?.state == .ready
                && journey.machine.creations.last?.isUnderWay == true
        }
        for _ in 0..<3 where journey.page != .finish {
            await journey.primary()
        }
        try #require(journey.page == .finish && journey.finish == .ready(job.machine), "\(journey.finish)")
        try await shootWelcome(fixture, journey, "finish-ready-agents-creating")
        await fixture.releaseDownloads()
    }

    private static func downloading(_ journey: WelcomeJourney) -> Bool {
        journey.machine.creations.allSatisfy {
            if case .creating(let progress?) = $0.state { progress.phase == .downloading } else { false }
        } && !journey.machine.creations.isEmpty
    }

    // As tall as the page and its bar, 640 points wide; symbol effects show their end.
    private func shootWelcome(
        _ fixture: WelcomeFixture, _ journey: WelcomeJourney, _ state: String, beta: Bool = false
    ) async throws {
        let view = WelcomeWindowView(journey: journey, handlers: fixture.handlers(screenshots, beta: beta))
            .symbolEffectsRemoved()
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: WelcomeWindowView.width, height: 400), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let size = CGSize(width: WelcomeWindowView.width, height: host.fittingSize.height.rounded(.up))
        try #require(size.height > 100, "\(state): \(size)")
        try expectDrawn(await screenshots.shoot(view, surface: "welcome", state: state, size: size))
    }

    // MARK: - Finish Updating

    @Test func update() async throws {
        let fixture = OnboardingFixtures.Update()
        let model = fixture.model()
        await model.check()
        try #require(model.rows.count == 4)
        try await shootTable(fixture.sheet(model), "update-sheet", "pending")
        try await shootPending(fixture.pending(model), "pending")

        let finishing = Task { await model.finish() }
        try await eventually(timeout: .seconds(5)) { model.rows.first?.step == .suspending }
        try await shootPending(fixture.pending(model), "finishing")
        fixture.failTheDrain()
        await finishing.value
        try #require(model.failure != nil)
        try await shootTable(fixture.sheet(model), "update-sheet", "failed")
        try await shootPending(fixture.pending(model), "failed")

        for (state, situation) in [
            ("replaced", OnboardingFixtures.Update.Situation.replaced),
            ("needs-approval", .needsApproval), ("read-only", .readOnly), ("other-copy", .otherCopy),
        ] {
            let fixture = OnboardingFixtures.Update(situation)
            let model = fixture.model()
            await fixture.reach(model)
            try await shootPending(fixture.pending(model), state)
        }
    }

    // MARK: - Collect Diagnostics

    @Test func diagnostics() async throws {
        let fixture = try await OnboardingFixtures.Diagnostics()
        let model = fixture.model()
        await model.load()
        try #require(model.plan != nil)
        try await shootDiagnostics(fixture.view(model), "choosing")

        let unanswered = try await OnboardingFixtures.Diagnostics(answers: false)
        let alone = unanswered.model()
        await alone.load()
        try await shootDiagnostics(unanswered.view(alone), "no-answer")
        await alone.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip"))
        guard case .saved(_, _, let leftOut) = alone.phase else {
            Issue.record("\(alone.phase)")
            return
        }
        try #require(!leftOut.isEmpty)
        try await shootDiagnostics(unanswered.view(alone), "saved-left-out")

        fixture.logs.script = .hangs
        let saving = Task { await model.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip")) }
        try await eventually(timeout: .seconds(5)) { model.phase == .collecting(.readingLog) }
        try await shootDiagnostics(fixture.view(model), "collecting")
        model.cancel()
        await saving.value

        fixture.logs.script = .answers
        await model.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip"))
        try await shootDiagnostics(fixture.view(model), "saved")

        let failing = try await OnboardingFixtures.Diagnostics(writeFails: true)
        let refused = failing.model()
        await refused.load()
        await refused.save(to: URL(filePath: "/Volumes/Backup/OSMates-Diagnostics.zip"))
        try await shootDiagnostics(failing.view(refused), "failed")
    }

    // MARK: - Move to Applications

    // The alert's content as NSAlert lays it out, with the app's icon, which NSAlert takes from the app (ADR-0213). The
    // compiled icon reads at once, where Icon Services draws a placeholder first.
    @Test func moveToApplications() async throws {
        let compiled = ProcessInfo.processInfo.environment["OSMATES_SCREENSHOT_APP"].flatMap {
            NSImage(contentsOf: URL(filePath: $0).appending(path: "Contents/Resources/OSMates.icns"))
        }
        var size = CGSize.zero
        let view: @MainActor () -> NSView = {
            let alert = MoveToApplicationsAlert.make()
            alert.icon = compiled ?? screenshots.appIcon
            alert.layout()
            let content = alert.window.contentView ?? NSView()
            size = content.frame.size
            content.removeFromSuperview()
            return content
        }
        _ = view()
        try expectDrawn(await screenshots.shoot(view, surface: "move-to-applications", state: "launch", size: size))
    }

    // MARK: - Shooting

    private func shoot(
        _ view: some View, _ surface: String, _ state: String, size: CGSize, smallest: CGSize
    ) async throws {
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: smallest, small: true))
    }

    private func shootDiagnostics(_ view: some View, _ state: String) async throws {
        try await shoot(
            view, "diagnostics", state, size: DiagnosticsView.idealSize, smallest: DiagnosticsView.minimumSize)
    }

    // Lists and tables fill their rows on later turns, which LibraryShots waits for.
    private func shootTable(_ view: some View, _ surface: String, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        for (size, small) in [(FinishUpdatingView.idealSize, false), (FinishUpdatingView.minimumSize, true)] {
            try await shots.expect(view, state, small: small, size: size)
            try await expectContained(view, size: size)
        }
    }

    private func shootPending(_ view: some View, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "update-pending")
        for (size, small) in [(LibraryShots.size, false), (LibraryShots.narrow, true)] {
            try await shots.expect(view, state, small: small)
            try await expectContained(view, size: size)
        }
    }

    // A table that is wider than its view scrolls sideways and cuts its last column off at the edge.
    private func expectContained(_ view: some View, size: CGSize) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!window.isVisible)
        let tables = Self.tables(in: host)
        try #require(!tables.isEmpty)
        for table in tables {
            let width = try #require(table.enclosingScrollView?.contentView.bounds.width)
            #expect(table.frame.width <= width + 0.5, "\(size): \(table.frame.width) points in \(width)")
            for row in 0..<table.numberOfRows {
                for column in 0..<table.numberOfColumns {
                    let content = table.view(atColumn: column, row: row, makeIfNecessary: false)?.subviews ?? []
                    for view in content {
                        #expect(
                            view.fittingSize.height <= view.frame.height + 0.5,
                            "\(size): row \(row) column \(column) needs \(view.fittingSize.height) of \(view.frame.height)"
                        )
                    }
                }
            }
        }
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}

// Synthetic accounts and machines keep personal data out of screenshots.
@MainActor
enum OnboardingFixtures {
    static func ssh() -> SSHSetup {
        SSHSetup(
            backup: "", command: "osmates", includeStatus: { .installed },
            install: {}, uninstall: {}, openTerminal: { _ in }, openVSCode: { _, _ in }, vsCodeAvailable: { false },
            macNetworks: { SSHSetup.Networks(subnets: [], addresses: []) })
    }

    // An earlier osmatesd that still runs a machine, one that is still starting, one on an engine this update changes,
    // and a job.
    @MainActor
    struct Update {
        enum Situation {
            case pending, replaced, needsApproval, readOnly, otherCopy
        }

        static let machine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running")
        static let starting = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000002", name: "fedora", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running", refusal: "it is still starting")
        static let engine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000003", name: "windows-11", kind: .machine, library: true,
            engine: true, engineRevision: "e0", memory: 8 << 30, state: "running")
        static let job = UpdatePlan.Item(
            id: "job-0123456789ab", name: "vm exec debian", kind: .job, state: "running on debian")
        static let application = "/Applications/OSMates.app"

        let situation: Situation
        let app = FakeInstalledApp(own: .build(FakeInstalledApp.b))
        let agent = FakeLaunchAgentControl(registeredBuild: FakeInstalledApp.a.signature)
        let service: FakeUpdateService

        init(_ situation: Situation = .pending) {
            self.situation = situation
            let identity = ServiceIdentity(
                build: FakeInstalledApp.a,
                application: situation == .otherCopy ? "/Users/alex/Downloads/OSMates.app" : Self.application,
                processIdentifier: 512, phase: .outdated)
            service = FakeUpdateService(
                identity: identity,
                plan: UpdatePlan(
                    phase: .outdated, room: 100 << 30, items: [Self.machine, Self.starting, Self.engine, Self.job]))
        }

        func model() -> UpdateModel {
            let transition = UpdateTransition(
                service: service, app: app, agent: agent, loginJob: FakeLaunchAgentControl(),
                remoteHelper: FakeLaunchAgentControl(), lock: FakeBundleLock(),
                lockFile: URL(filePath: "/tmp/finish-update.lock"), processIdentifier: 300, isIdle: { true },
                timing: UpdateTransition.Timing(
                    poll: .milliseconds(10), registerRetry: (.milliseconds(10), .milliseconds(100)),
                    identityWait: .milliseconds(200), bringBackWait: .milliseconds(200)))
            return UpdateModel(transition: transition, installedVersion: "0.2.99", relaunch: {})
        }

        // The update ends in a situation the app reaches by itself.
        func reach(_ model: UpdateModel) async {
            switch situation {
            case .pending, .otherCopy:
                await model.check()
            case .replaced:
                app.replace(with: AppBuild(version: "0.3.0", signature: "dddd4444"))
                await model.check()
            case .readOnly:
                app.isOnReadOnlyVolume = true
                await model.check()
            case .needsApproval:
                agent.requireApproval()
                service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
                service.onDrain { plan in
                    var ready = plan
                    ready.phase = .ready
                    ready.items = []
                    return ready
                }
                await model.check()
                await model.finish()
            }
        }

        // The drain suspends the first machine until the test fails its step.
        func failTheDrain() {
            var failing = Self.machine
            failing.step = .failed
            failing.reason = "its memory could not be saved"
            service.set(
                plan: UpdatePlan(
                    phase: .draining, room: 100 << 30, items: [failing, Self.starting, Self.engine, Self.job]))
        }

        func sheet(_ model: UpdateModel) -> some View {
            prepareDrain()
            return FinishUpdatingView()
                .environment(model)
        }

        private func prepareDrain() {
            service.onDrain { plan in
                var draining = plan
                draining.phase = .draining
                draining.items[0].step = .suspending
                return draining
            }
        }

        func pending(_ model: UpdateModel) -> some View {
            LibraryShell(
                selection: .constant(nil), machineView: .constant(.overview),
                sections: LibrarySections(entries: LibraryFixtures.items().filter { $0.isInLibrary }),
                detail: .updatePending, search: .constant(""),
                unavailable: LibraryUnavailable(.off),
                destination: { _ in EmptyView() },
                updatePending: {
                    UpdatePendingView()
                        .environment(model)
                        .environment(
                            ServiceRegistration(
                                control: FakeLaunchAgentControl(status: .requiresApproval),
                                loginJob: FakeLaunchAgentControl(), remoteHelper: FakeLaunchAgentControl(),
                                isOnReadOnlyVolume: false, build: nil, openLoginItems: {}, whenRegistered: {}))
                })
        }
    }

    // osmatesd with a running machine, a report folder and a log, as Help > Collect Diagnostics… reads them.
    @MainActor
    struct Diagnostics {
        nonisolated static let date = Date(timeIntervalSince1970: 1_793_170_992)

        let supervisor: VirtualMachineSupervisor
        let service: TracedService
        let logs = FakeSystemLog()
        let writeFails: Bool

        init(answers: Bool = true, writeFails: Bool = false) async throws {
            let store = FakeMachineStore()
            supervisor = VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [7]), processIdentifier: 1,
                version: "1")
            service = TracedService(supervisor)
            self.writeFails = writeFails
            for name in ["debian", "ubuntu"] {
                _ = try await supervisor.createMachine(
                    MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
            }
            let debian = try #require(try await supervisor.virtualMachines().first { $0.name == "debian" })
            _ = try await supervisor.startMachine(named: "debian")
            _ = try await supervisor.checkIn(debian.id, worker: 7, control: FakeMachineControl())
            try await supervisor.report(.running, detail: nil, for: debian.id)
            if !answers {
                service.statusScript = .hangs
            }
        }

        func model() -> DiagnosticsModel {
            let reports = FakeDiagnosticReports()
            let collector = DiagnosticsCollector(
                service: service, jobs: FakeJobList(), audit: FakeAuditService(), daemonLog: FakeDaemonLog(),
                log: logs, reports: reports, host: FakeHostFacts(),
                app: AppFacts(build: nil, path: "/Applications/OSMates.app", channel: nil, agents: []),
                bounds: DiagnosticsCollector.Bounds(
                    answer: .milliseconds(300), log: .seconds(5), agent: .milliseconds(200)))
            let writeFails = writeFails
            return DiagnosticsModel(
                collector: collector, selecting: "debian",
                write: { url, _ in
                    if writeFails {
                        throw CocoaError(.fileWriteVolumeReadOnly, userInfo: [NSFilePathErrorKey: url.path])
                    }
                },
                now: { Self.date }, timeZone: { TimeZone(identifier: "Europe/Berlin") ?? .gmt })
        }

        func view(_ model: DiagnosticsModel) -> some View {
            DiagnosticsView(model: model)
        }
    }
}
