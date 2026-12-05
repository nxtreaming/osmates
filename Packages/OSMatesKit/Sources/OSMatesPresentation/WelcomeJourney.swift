import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The first run: one decision per page of the Welcome window, over the models Settings and the library use. At first
// launch a page shows only while it has something to ask, so a person who passed the old welcome sees only what is
// left. Done and the window's close finish it; a quit does not (ADR-0236).
@MainActor
@Observable
public final class WelcomeJourney {
    public enum Opening: Hashable, Sendable {
        case firstLaunch
        // Help > Welcome to OSMates: every page of this build, each in its live state.
        case help
        // The library's Get Started…, at the first machine once a goal was chosen.
        case emptyLibrary
    }

    public enum Page: Hashable, Sendable, CaseIterable {
        case start, service, machine, account, reports, agents, finish
    }

    // A change the person did not make, which VoiceOver announces.
    public enum Announcement: Hashable, Sendable {
        case serviceOn
        case signedIn
        case machineReady(String)
        case creationFailed(String)
    }

    public struct Notice: Identifiable, Hashable, Sendable {
        public let id = UUID()
        public var announcement: Announcement
    }

    // What the last page says of the first machines.
    public enum Finish: Hashable, Sendable {
        case creating(String)
        case ready(String)
        case agentsCreating
        case agentsReady
        case noMachine
        case failed(String, Explanation)
    }

    // The prompt the last page offers to copy into a connected agent.
    public struct TryIt: Hashable, Sendable {
        public enum Prompt: Hashable, Sendable {
            case runInNewMachine
            case screenshot(of: String)
        }

        public var agent: String
        public var prompt: Prompt

        public init(agent: String, prompt: Prompt) {
            self.agent = agent
            self.prompt = prompt
        }
    }

    // The machine the library selects as the window goes.
    public struct Exit: Hashable, Sendable {
        public var selection: String?

        public init(selection: String?) {
            self.selection = selection
        }
    }

    public let opening: Opening
    public var goal: WelcomeGoal
    public private(set) var page = Page.start
    // The first page is decided: the agent apps read, and osmatesd's listing when it runs.
    public private(set) var isReady = false
    public private(set) var notice: Notice?

    public let service: ServiceStep
    public let machine: FirstMachineStep
    // Nil in a build without the official app's account.
    public let account: AccountStep?
    public let reports: ReportsModel
    public let agents: AgentsStep

    private var history: [Page] = []
    private var visited: Set<Page> = []
    private var isWorking = false
    private var isClosed = false
    @ObservationIgnored private var hadMachines = false
    @ObservationIgnored private var goalAnswered = false
    @ObservationIgnored private var askedToNotify = false
    @ObservationIgnored private var turnedChecksOn = false
    // Page 2 found the service off, so it goes on by itself once a read finds it on.
    @ObservationIgnored private var awaitsService = false
    @ObservationIgnored private var announcedStates: [String: FirstMachineStep.Creation.State] = [:]
    @ObservationIgnored private let record: WelcomeRecord
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let updates: SoftwareUpdater?
    @ObservationIgnored private let open: @MainActor (WelcomeLink) -> Void
    @ObservationIgnored private let clock: any Clock<Duration>

    // `updates` is nil in a build without Sparkle; `open` opens the download page and the problem report.
    public init(
        opening: Opening, record: WelcomeRecord, library: LibraryModel, registration: ServiceRegistration,
        account: AccountModel?, reports: ReportsModel, agentApps: AgentAppsModel, questions: AgentQuestions?,
        updates: SoftwareUpdater?, defaultUser: String, availableKeys: @escaping @MainActor () -> [String],
        open: @escaping @MainActor (WelcomeLink) -> Void, clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.opening = opening
        self.record = record
        self.library = library
        self.updates = updates
        self.open = open
        self.clock = clock
        goal = record.goal ?? .desktop
        service = ServiceStep(registration: registration)
        machine = FirstMachineStep(
            library: library, defaultUser: defaultUser, availableKeys: availableKeys, clock: clock)
        self.account = account.map(AccountStep.init)
        self.reports = reports
        agents = AgentsStep(apps: agentApps, questions: questions)
        agentApps.whenApplied = { [weak self] done in self?.applied(done) }
    }

    // MARK: - Pages

    // Reads what decides the pages, then shows the first. The goal defaults to Both when an agent app is on this Mac.
    public func begin() async {
        guard !isReady else { return }
        service.registration.refresh()
        await agents.refresh()
        let remembered = record.goal
        goalAnswered = remembered != nil
        goal = remembered ?? .suggested(agentAppFound: !agents.found.isEmpty)
        if service.registration.isEnabled {
            _ = await machine.waitForService()
            await account?.model.refresh()
        }
        hadMachines = library.isLoaded && !library.isEmpty
        page = Page.allCases.first(where: applies) ?? .finish
        await arrive()
        isReady = true
    }

    // The pages that apply now, in order; a page once shown stays.
    public var pages: [Page] {
        Page.allCases.filter(applies)
    }

    private func applies(_ page: Page) -> Bool {
        if visited.contains(page) { return true }
        switch page {
        case .start:
            switch opening {
            case .firstLaunch: return !hadMachines
            case .help: return true
            case .emptyLibrary: return !goalAnswered
            }
        case .service:
            return opening == .help || !service.registration.isEnabled
        case .machine:
            return opening != .firstLaunch || !hadMachines
        case .account:
            guard let account, account.isInThisBuild else { return false }
            return opening == .help || account.model.offersSignIn
        case .reports:
            return reports.canChange
        case .agents:
            return opening == .help || (goalAnswered && goal.includesAgents) || agents.offersConnect
        case .finish:
            return true
        }
    }

    private func advance() async {
        let later = Page.allCases.drop { $0 != page }.dropFirst()
        guard let next = later.first(where: applies) else { return }
        history.append(page)
        page = next
        await arrive()
    }

    private func arrive() async {
        visited.insert(page)
        switch page {
        case .service:
            awaitsService = !service.isDone
        case .machine:
            await machine.prepare(goal: goal, listingLibrary: opening != .firstLaunch)
        case .agents:
            await agents.refresh()
        // Sparkle checks once the page that says so shows, or at the end without it (ADR-0083).
        case .reports, .finish:
            turnUpdateChecksOn()
        case .start, .account:
            break
        }
    }

    private func turnUpdateChecksOn() {
        guard !turnedChecksOn, let updates, updates.isAvailable, !updates.hasChosenAutomaticChecks else { return }
        turnedChecksOn = true
        updates.setAutomaticallyChecksForUpdates(true)
    }

    // The creation status line's Show, from any later page.
    public func showFirstMachine() async {
        guard page != .machine, !isBusy else { return }
        history.append(page)
        page = .machine
        await arrive()
    }

    // MARK: - Buttons

    public var isBusy: Bool {
        isWorking || service.state == .working || machine.phase == .checkingRoom
            || account?.state == .signingIn
    }

    public var buttons: WelcomeButtons {
        let canGoBack = !history.isEmpty && !isBusy
        switch page {
        case .start:
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.continue, isBusy: isWorking))
        case .service:
            return WelcomeButtons(canGoBack: canGoBack, secondary: serviceSecondary, primary: servicePrimary)
        case .machine:
            return machineButtons(canGoBack: canGoBack)
        case .account:
            return accountButtons(canGoBack: canGoBack)
        case .reports:
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.continue))
        case .agents:
            return WelcomeButtons(
                canGoBack: canGoBack, secondary: WelcomeButton(.setUpLater),
                primary: WelcomeButton(.continue, isEnabled: agents.canContinue))
        case .finish:
            if case .failed = finish, let failure = machine.failure {
                return failureButtons(canGoBack: canGoBack, for: failure)
            }
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.done, isBusy: isWorking))
        }
    }

    private var servicePrimary: WelcomeButton {
        switch service.state {
        case .asking, .done: WelcomeButton(.continue, isBusy: isWorking)
        case .working: WelcomeButton(.continue, isBusy: true)
        case .waitingForApproval: WelcomeButton(.openLoginItems)
        case .missingFromApp: WelcomeButton(.openDownloadPage)
        case .failed: WelcomeButton(.tryAgain, isBusy: isWorking)
        }
    }

    private var serviceSecondary: WelcomeButton? {
        guard case .failed = service.state else { return nil }
        return WelcomeButton(.reportProblem, isEnabled: !isBusy)
    }

    // A stopped creation: Try Again resumes it, Choose Another System deletes it and asks again. One whose file's copy
    // was cut waits for the page's Choose the File and Resume….
    private func failureButtons(canGoBack: Bool, for creation: FirstMachineStep.Creation) -> WelcomeButtons {
        guard creation.canResume else {
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.chooseAnotherSystem, isBusy: isWorking))
        }
        return WelcomeButtons(
            canGoBack: canGoBack, secondary: WelcomeButton(.chooseAnotherSystem, isEnabled: !isBusy),
            primary: WelcomeButton(.tryAgain, isEnabled: creation.neededFile == nil, isBusy: isWorking))
    }

    private func machineButtons(canGoBack: Bool) -> WelcomeButtons {
        let later = WelcomeButton(.createLater, isEnabled: !isBusy)
        let create = WelcomeAction.createMachines(machine.count)
        switch machine.phase {
        case .loading:
            return WelcomeButtons(
                canGoBack: canGoBack, secondary: later, primary: WelcomeButton(create, isEnabled: false))
        case .notAnswering:
            return WelcomeButtons(
                canGoBack: canGoBack, secondary: later, primary: WelcomeButton(.tryAgain, isBusy: isWorking))
        case .unavailable:
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.createLater))
        case .choosing, .refused:
            return WelcomeButtons(
                canGoBack: canGoBack, secondary: later,
                primary: WelcomeButton(create, isEnabled: machine.canCreate, isBusy: isWorking))
        case .checkingRoom:
            return WelcomeButtons(canGoBack: canGoBack, secondary: later, primary: WelcomeButton(create, isBusy: true))
        case .created:
            if let failure = machine.failure {
                return failureButtons(canGoBack: canGoBack, for: failure)
            }
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.continue))
        }
    }

    private func accountButtons(canGoBack: Bool) -> WelcomeButtons {
        let later = WelcomeButton(.signInLater, isEnabled: !isBusy)
        switch account?.state {
        case .signingIn?:
            return WelcomeButtons(canGoBack: canGoBack, secondary: later, primary: WelcomeButton(.signIn, isBusy: true))
        case .failed?:
            return WelcomeButtons(canGoBack: canGoBack, secondary: later, primary: WelcomeButton(.tryAgain))
        case .signedIn?, nil:
            return WelcomeButtons(canGoBack: canGoBack, primary: WelcomeButton(.continue))
        case .asking?:
            return WelcomeButtons(canGoBack: canGoBack, secondary: later, primary: WelcomeButton(.signIn))
        }
    }

    // Return. Done ends the welcome, with what the app selects as the window goes.
    @discardableResult
    public func primary() async -> Exit? {
        let button = buttons.primary
        guard button.isEnabled else { return nil }
        return await perform(button.action)
    }

    // The page's skip or other action, which Escape takes when it is a skip.
    public func secondary() async {
        guard let button = buttons.secondary, button.isEnabled else { return }
        _ = await perform(button.action)
    }

    // Command-Left Bracket.
    public func back() async {
        guard buttons.canGoBack, let previous = history.popLast() else { return }
        page = previous
        await arrive()
    }

    private func perform(_ action: WelcomeAction) async -> Exit? {
        guard !isWorking else { return nil }
        isWorking = true
        defer { isWorking = false }
        switch action {
        case .continue:
            await continueFrom(page)
        case .createMachines:
            await machine.create()
            if machine.phase == .created {
                await createdMachines()
            }
        case .createLater, .signInLater, .setUpLater:
            await advance()
        case .openLoginItems:
            service.openLoginItems()
        case .openDownloadPage:
            open(.downloadPage)
        case .reportProblem:
            open(.reportProblem)
        case .tryAgain:
            await tryAgain()
        case .chooseAnotherSystem:
            await chooseAnotherSystem()
        case .signIn:
            await signIn()
        case .done:
            return await leave()
        }
        return nil
    }

    private func continueFrom(_ page: Page) async {
        switch page {
        case .start:
            record.remember(goal)
            goalAnswered = true
        case .service where !service.isDone:
            await registerService()
            return
        default:
            break
        }
        await advance()
    }

    // A creation from page 3 again after the last page showed goes back there.
    private func createdMachines() async {
        guard visited.contains(.finish) else {
            await advance()
            return
        }
        if history.last == .finish {
            history.removeLast()
        } else {
            history.append(page)
        }
        page = .finish
        await arrive()
    }

    private func registerService() async {
        await service.register()
        await serviceTurnedOn()
    }

    // The account lives in osmatesd, so sign-in's page knows only now whether it has something to ask, and the
    // library whether the first machine's page has.
    private func serviceTurnedOn() async {
        guard service.isDone else { return }
        awaitsService = false
        announce(.serviceOn)
        if opening == .firstLaunch, !visited.contains(.machine) {
            if !library.isLoaded {
                _ = await library.load()
            }
            hadMachines = hadMachines || (library.isLoaded && !library.isEmpty)
        }
        await account?.model.refresh()
        await advance()
    }

    private func tryAgain() async {
        switch page {
        case .service:
            await registerService()
        case .machine, .finish:
            if machine.phase == .created, let failure = machine.failure {
                await machine.resume(failure)
            } else if page == .machine {
                await machine.retry(goal: goal, listingLibrary: opening != .firstLaunch)
            }
        case .account:
            await signIn()
        case .start, .reports, .agents:
            break
        }
    }

    private func chooseAnotherSystem() async {
        guard let failure = machine.failure else { return }
        await machine.chooseAnotherSystem(instead: failure)
        guard page != .machine else { return }
        history.append(page)
        page = .machine
        await arrive()
    }

    private func signIn() async {
        guard let account else { return }
        await account.signIn()
        if account.state == .signedIn {
            announce(.signedIn)
        }
    }

    // MARK: - Following

    // While the window is open: each creation's pace every second, and every 2 seconds while page 2 waits for it, the
    // approval in Login Items, which no API announces. The app's own read as it becomes active counts too.
    public func run() async {
        var seconds = 0
        while !Task.isCancelled {
            guard (try? await clock.sleep(for: .seconds(1))) != nil else { return }
            seconds += 1
            machine.tick(by: .seconds(1))
            announceChanges()
            if page == .service, awaitsService, !isWorking,
                service.isDone || (seconds.isMultiple(of: 2) && service.state == .waitingForApproval)
            {
                await service.checkApproval()
                await serviceTurnedOn()
            }
        }
    }

    private func announceChanges() {
        for creation in machine.creations {
            let earlier = announcedStates.updateValue(creation.state, forKey: creation.name)
            switch creation.state {
            case .ready where earlier != .ready:
                announce(.machineReady(creation.name))
            case .failed where !Self.isFailure(earlier):
                announce(.creationFailed(creation.name))
            default:
                break
            }
        }
    }

    private static func isFailure(_ state: FirstMachineStep.Creation.State?) -> Bool {
        if case .failed? = state { true } else { false }
    }

    private func announce(_ announcement: Announcement) {
        notice = Notice(announcement: announcement)
    }

    // Agents' questions notify, so the first Connect asks whether OSMates may (ADR-0110 point 12).
    private func applied(_ done: AgentAppsModel.Done) {
        guard done.action == .connect, !askedToNotify, let ask = library.asksToNotify else { return }
        askedToNotify = true
        Task { await ask() }
    }

    // MARK: - The last page

    public var finish: Finish {
        let creations = machine.creations.filter { $0.state != .gone }
        if let desktop = creations.first(where: { $0.role == .desktop }) {
            switch desktop.state {
            case .failed(let explanation): return .failed(desktop.name, explanation)
            case .ready: return .ready(desktop.name)
            case .waiting, .creating, .gone: return .creating(desktop.name)
            }
        }
        if let agents = creations.first(where: { $0.role == .agents }) {
            switch agents.state {
            case .failed(let explanation): return .failed(agents.name, explanation)
            case .ready: return .agentsReady
            case .waiting, .creating, .gone: return .agentsCreating
            }
        }
        return .noMachine
    }

    // macOS on a Mac before macOS 27: the person finishes Setup Assistant in its window, then installs OSMates Agent.
    public var finishesSetupAssistant: Bool {
        guard let desktop = machine.desktop, desktop.template.system == .macOS, !desktop.asksPassword else {
            return false
        }
        return machine.creations.contains { $0.role == .desktop && $0.system == .macOS }
    }

    public var tryIt: TryIt? {
        guard let agent = agents.connected.first else { return nil }
        if goal.includesAgents {
            return TryIt(agent: agent.name, prompt: .runInNewMachine)
        }
        guard let desktop = machine.creations.first(where: { $0.role == .desktop && $0.state != .gone }) else {
            return nil
        }
        return TryIt(agent: agent.name, prompt: .screenshot(of: desktop.name))
    }

    // MARK: - Leaving

    // Done, or the window's close, which is finishing later: the welcome no longer opens by itself, and each desktop it
    // made starts once made, while OSMates runs. A quit calls neither.
    public func closed() async -> Exit {
        await leave()
    }

    private func leave() async -> Exit {
        let creations = machine.creations.filter { $0.state != .gone }
        guard !isClosed else {
            return Exit(selection: Self.selection(in: creations))
        }
        isClosed = true
        machine.abandon()
        record.markFinished()
        for creation in creations where creation.role == .desktop && (creation.isUnderWay || creation.state == .ready) {
            library.startWhenCreated(creation.name)
        }
        if creations.contains(where: { $0.role == .desktop && $0.state == .ready }) {
            try? await library.reloadListing()
        }
        return Exit(selection: Self.selection(in: creations))
    }

    private static func selection(in creations: [FirstMachineStep.Creation]) -> String? {
        (creations.first { $0.role == .desktop } ?? creations.first)?.name
    }
}
