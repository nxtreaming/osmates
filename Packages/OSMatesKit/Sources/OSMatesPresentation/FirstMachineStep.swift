import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The welcome's first machines: the goal's offers, New Machine's form, rules and room check for each, and the
// creations as the library lists them. Both makes a desktop and the template for agents at once: creations of one image
// share its download, and a set-up boot past the edition's limit waits its turn (ADR-0236).
@MainActor
@Observable
public final class FirstMachineStep {
    public enum Phase: Hashable, Sendable {
        // osmatesd has not listed its templates and the Mac yet.
        case loading
        // No answer within 20 seconds, with the connection's problem when there is one.
        case notAnswering(Explanation?)
        case unavailable(Explanation)
        case choosing
        case checkingRoom
        case refused(Explanation)
        // The creations started, which `creations` follows.
        case created
    }

    public struct Creation: Hashable, Sendable, Identifiable {
        public enum State: Hashable, Sendable {
            // Its job runs but the library lists it not yet.
            case waiting
            case creating(CreationProgress?)
            case ready
            case failed(Explanation)
            // Deleted from the library.
            case gone
        }

        public var name: String
        public var role: FirstMachineOffer.Role
        public var system: GuestOperatingSystem
        public var state: State
        // While it downloads, once its pace holds (DownloadPace).
        public var timeLeft: Duration?
        public var isStalled: Bool
        // Try Again resumes it; one osmatesd refused before listing it has nothing to resume.
        public var canResume: Bool
        // Its copy of the person's file was cut, so only Choose the File and Resume… goes on (ADR-0122).
        public var neededFile: InstallationFileKind?

        public var id: String { name }

        public var isUnderWay: Bool {
            switch state {
            case .waiting, .creating: true
            case .ready, .failed, .gone: false
            }
        }
    }

    static let serviceWait = Duration.seconds(20)
    static let servicePoll = Duration.milliseconds(500)

    public private(set) var phase = Phase.loading
    public private(set) var offers: [FirstMachineOffer] = []
    public private(set) var desktop: FirstMachineOffer?
    // Both: the template for agents comes with the desktop.
    public var alsoForAgents = true
    // New Machine's models, whose name, password and installation file the page edits, and whose rules and room
    // decide Create.
    public private(set) var desktopForm: MachineCreatorModel?
    public private(set) var agentsForm: MachineCreatorModel?
    // The library's machines when the page opens on Help or from the empty state.
    public private(set) var inLibrary: [String] = []

    private struct Started: Hashable {
        var name: String
        var role: FirstMachineOffer.Role
        var system: GuestOperatingSystem
        var listed = false
        // osmatesd refused its job before it began.
        var refusal: Explanation?
    }

    private var started: [Started] = []
    private var paces: [String: DownloadPace] = [:]
    private var elapsed = Duration.zero
    @ObservationIgnored private var goal = WelcomeGoal.desktop
    @ObservationIgnored private var preparedGoal: WelcomeGoal?
    // The window closed while the room was measured: no job starts.
    @ObservationIgnored private var isAbandoned = false
    @ObservationIgnored private var serviceWaitEnded = false
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let defaultUser: String
    @ObservationIgnored private let availableKeys: @MainActor () -> [String]
    @ObservationIgnored private let clock: any Clock<Duration>

    init(
        library: LibraryModel, defaultUser: String, availableKeys: @escaping @MainActor () -> [String],
        clock: any Clock<Duration>
    ) {
        self.library = library
        self.defaultUser = defaultUser
        self.availableKeys = availableKeys
        self.clock = clock
    }

    // The desktop's line first, then the template for agents', whichever started first.
    public var creations: [Creation] {
        (started.filter { $0.role == .desktop } + started.filter { $0.role == .agents }).map(creation)
    }

    // A creation that stopped, the desktop's before the template's, as the last page names it.
    public var failure: Creation? {
        let failed = creations.filter { if case .failed = $0.state { true } else { false } }
        return failed.first { $0.role == .desktop } ?? failed.first
    }

    // Create Machine, or Create Machines with Both's second.
    public var count: Int {
        max(chosenForms.count, 1)
    }

    public var canCreate: Bool {
        switch phase {
        case .choosing, .refused: chosenForms.allSatisfy { isReady($0.offer, $0.form) } && !chosenForms.isEmpty
        default: false
        }
    }

    // MARK: - Choosing

    // A page shown again for the same goal keeps what the person typed; one with creations keeps them.
    func prepare(goal: WelcomeGoal, listingLibrary: Bool) async {
        isAbandoned = false
        guard started.isEmpty else { return }
        if preparedGoal == goal {
            switch phase {
            case .choosing, .checkingRoom, .refused: return
            case .loading, .notAnswering, .unavailable, .created: break
            }
        }
        await load(goal: goal, listingLibrary: listingLibrary)
    }

    private func load(goal: WelcomeGoal, listingLibrary: Bool) async {
        self.goal = goal
        preparedGoal = nil
        phase = .loading
        guard await waitForService() else {
            phase = .notAnswering(library.connectionProblem.map(Explanation.init))
            return
        }
        guard let host = library.status?.host, host.virtualizationIsSupported else {
            phase = .unavailable(HostCapacity.virtualizationUnavailable)
            return
        }
        inLibrary = listingLibrary ? library.items.filter { !$0.isCreation }.map(\.name) : []
        offers = Self.offers(
            goal: goal, host: host, templates: library.templates, restoreImage: nil,
            hasTemplateForAgents: hasTemplateForAgents)
        desktopForm = nil
        desktop = nil
        if let first = offers.first(where: { $0.role == .desktop }) {
            await choose(first)
        }
        agentsForm = offers.first { $0.role == .agents }.flatMap(form)
        preparedGoal = goal
        phase = .choosing
    }

    // Try Again after osmatesd did not answer.
    func retry(goal: WelcomeGoal, listingLibrary: Bool) async {
        _ = await library.load()
        await load(goal: goal, listingLibrary: listingLibrary)
    }

    func abandon() {
        isAbandoned = true
    }

    // The system and desktop the page shows; a password already typed stays for the next that takes one. macOS asks
    // Apple only now.
    public func choose(_ offer: FirstMachineOffer) async {
        guard offer.role == .desktop, offers.contains(offer), phase != .checkingRoom,
            !started.contains(where: { $0.role == .desktop })
        else { return }
        let password = desktopForm?.password ?? ""
        let confirmation = desktopForm?.passwordConfirmation ?? ""
        desktop = offer
        desktopForm = form(for: offer)
        if let desktopForm, desktopForm.takesPassword {
            desktopForm.password = password
            desktopForm.passwordConfirmation = confirmation
        }
        if offer.template.id == RestoreImage.catalogID {
            await askApple()
        }
        if case .refused = phase {
            phase = .choosing
        }
    }

    // Apple's newest image for this Mac, again after it did not answer.
    public func askApple() async {
        guard let desktopForm, desktop?.template.id == RestoreImage.catalogID else { return }
        await desktopForm.loadRestoreImage()
        guard let host = library.status?.host else { return }
        offers = Self.offers(
            goal: goal, host: host, templates: library.templates, restoreImage: desktopForm.latestRestoreImage,
            hasTemplateForAgents: hasTemplateForAgents)
        desktop = offers.first { $0.id == RestoreImage.catalogID }
    }

    public var appleDidNotAnswer: Bool {
        desktop?.availability == .waitingForApple && desktopForm?.latestRestoreImageProblem != nil
    }

    // The ISO chosen or dropped on Windows' row, which osmatesd reads through its descriptor.
    public func chooseFile(_ file: HandedFile) async {
        await desktopForm?.chooseFile(file)
    }

    private static func offers(
        goal: WelcomeGoal, host: HostCapacity, templates: [MachineTemplate], restoreImage: RestoreImage?,
        hasTemplateForAgents: Bool
    ) -> [FirstMachineOffer] {
        let offers = FirstMachineOffer.offers(
            goal: goal, host: host, templates: templates, restoreImage: restoreImage)
        // One template for agents serves every run (ADR-0162 point 3); one in the library or under way stays.
        return hasTemplateForAgents ? offers.filter { $0.role != .agents } : offers
    }

    private var hasTemplateForAgents: Bool {
        let machines = library.items.filter { !$0.isCreation }.compactMap(\.configuration)
        return AgentTemplate.newest(in: machines) != nil
            || library.items.contains { $0.creation.map(AgentTemplate.isMaking) == true }
    }

    private func form(for offer: FirstMachineOffer) -> MachineCreatorModel? {
        guard let form = library.makeCreator(defaultUser: defaultUser, availableKeys: availableKeys()) else {
            return nil
        }
        form.choose(id: offer.template.id)
        return form.template?.id == offer.template.id ? form : nil
    }

    private var chosenForms: [(offer: FirstMachineOffer, form: MachineCreatorModel)] {
        var forms: [(FirstMachineOffer, MachineCreatorModel)] = []
        if let desktop, let desktopForm {
            forms.append((desktop, desktopForm))
        }
        if let agents = offers.first(where: { $0.role == .agents }), let agentsForm,
            goal == .agents || alsoForAgents
        {
            forms.append((agents, agentsForm))
        }
        return forms
    }

    private func isReady(_ offer: FirstMachineOffer, _ form: MachineCreatorModel) -> Bool {
        switch offer.availability {
        case .ready: !form.hasErrors
        case .needsFile: form.installationFile != nil && !form.hasErrors
        case .waitingForApple, .needsMacOS: false
        }
    }

    // MARK: - Creating

    // New Machine's room check for each machine, then the creations: none starts unless each has room.
    func create() async {
        guard canCreate else { return }
        let forms = chosenForms
        phase = .checkingRoom
        for (_, form) in forms {
            await form.estimateNow()
            guard !isAbandoned else {
                phase = .choosing
                return
            }
            guard form.canCreate else {
                phase = Self.refusal(of: form).map(Phase.refused) ?? .choosing
                return
            }
        }
        for (offer, form) in forms {
            await start(offer, form)
        }
        let refusals = started.compactMap(\.refusal)
        if refusals.count == started.count {
            started = []
            phase = refusals.first.map(Phase.refused) ?? .choosing
        } else {
            phase = .created
        }
    }

    // A creation New Machine started from this page, by Other Systems… or for a file, which becomes the desktop. With
    // Both, the template for agents follows it.
    public func adopt(_ job: JobStatus, from creator: MachineCreatorModel) async {
        guard let template = creator.template else { return }
        library.holdWindowUntilTheWelcomeEnds(job.machine)
        await library.handOff(job, from: creator)
        started.removeAll { $0.role == .desktop }
        started.insert(Started(name: job.machine, role: .desktop, system: template.system), at: 0)
        phase = .created
        guard goal == .both, alsoForAgents, !started.contains(where: { $0.role == .agents }),
            let agents = offers.first(where: { $0.role == .agents }), let agentsForm
        else { return }
        await agentsForm.estimateNow()
        guard agentsForm.canCreate else {
            var refused = Started(name: agentsForm.name, role: .agents, system: agents.template.system)
            refused.refusal = Self.refusal(of: agentsForm)
            if refused.refusal != nil {
                started.append(refused)
            }
            return
        }
        await start(agents, agentsForm)
    }

    private func start(_ offer: FirstMachineOffer, _ form: MachineCreatorModel) async {
        let name = form.name
        let index = started.firstIndex { $0.name == name } ?? started.endIndex
        started.removeAll { $0.name == name }
        let entry = Started(name: name, role: offer.role, system: offer.template.system)
        guard let job = await form.create() else {
            var refused = entry
            refused.refusal = form.failure.map(Explanation.init) ?? Self.refusal(of: form)
            if refused.refusal != nil {
                started.insert(refused, at: min(index, started.endIndex))
            }
            return
        }
        var listed = entry
        listed.name = job.machine
        started.insert(listed, at: min(index, started.endIndex))
        // The library selects the first machine only; the welcome's end selects again and brings its window forward.
        library.holdWindowUntilTheWelcomeEnds(job.machine)
        await library.handOff(job, from: form, selecting: started.count == 1)
    }

    private static func refusal(of form: MachineCreatorModel) -> Explanation? {
        if let failure = form.estimateFailure {
            return Explanation(failure)
        }
        let errors = form.problems.filter { $0.severity == .error }
        if !errors.isEmpty {
            return Explanation(problem: errors.map(\.description).joined(separator: " "))
        }
        guard let estimate = form.estimate, !estimate.isEnough else { return nil }
        return ServiceError.insufficientSpace(
            needed: estimate.needed, available: estimate.available, volume: estimate.volumeName, purpose: .creation
        ).explanation
    }

    // MARK: - Following

    // Each second the welcome follows its creations: each download's pace and a creation the library dropped.
    func tick(by step: Duration) {
        elapsed += step
        for index in started.indices {
            let name = started[index].name
            let item = library.items.first { $0.name == name }
            if item != nil {
                started[index].listed = true
            }
            if case .creating(.downloading(let received, _), _)? = item?.state {
                paces[name, default: DownloadPace()].record(received: received, at: elapsed)
            } else {
                paces[name] = nil
            }
        }
    }

    // Try Again on a creation that stopped: its resume.
    public func resume(_ creation: Creation) async {
        guard creation.neededFile == nil,
            let item = library.items.first(where: { $0.name == creation.name && $0.canResume })
        else { return }
        await library.resume(item)
    }

    // Choose the File and Resume…, or the file dropped on the page; the library refuses another kind of file.
    public func resume(_ creation: Creation, with file: OpenedFile) async {
        guard let item = library.items.first(where: { $0.name == creation.name && $0.canResume }) else { return }
        await library.resume(item, dropped: file)
    }

    // Choose Another System: the creation goes and the page asks again.
    public func chooseAnotherSystem(instead creation: Creation) async {
        if let item = library.items.first(where: { $0.name == creation.name }) {
            await library.delete(item)
        }
        started.removeAll { $0.name == creation.name }
        await load(goal: goal, listingLibrary: !inLibrary.isEmpty)
    }

    private func creation(_ started: Started) -> Creation {
        var creation = Creation(
            name: started.name, role: started.role, system: started.system, state: .waiting, timeLeft: nil,
            isStalled: false, canResume: false, neededFile: nil)
        if let refusal = started.refusal {
            creation.state = .failed(refusal)
            return creation
        }
        guard let item = library.items.first(where: { $0.name == started.name }) else {
            if let refusal = library.refusedCreations[started.name] {
                creation.state = .failed(refusal)
            } else if started.listed {
                creation.state = .gone
            }
            return creation
        }
        guard item.isCreation else {
            creation.state = .ready
            return creation
        }
        switch item.state {
        case .creating(let step, _):
            creation.state = .creating(CreationProgress(step))
            if case .downloading(let received, let total) = step, let pace = paces[started.name] {
                creation.timeLeft = pace.timeLeft(received: received, total: total)
                creation.isStalled = pace.isStalled(at: elapsed)
            }
        case .interrupted(let interruption):
            creation.state = .failed(item.failure ?? Self.explanation(of: interruption))
            creation.canResume = item.canResume
            creation.neededFile = item.neededFileKind
        default:
            creation.state = .creating(nil)
        }
        return creation
    }

    private static func explanation(of interruption: CreationInterruption) -> Explanation {
        if case .failed(let explanation) = interruption {
            return explanation
        }
        return Explanation(problem: interruption.text)
    }

    // MARK: - osmatesd's answer

    private var isServiceReady: Bool {
        library.status != nil && !library.templates.isEmpty
    }

    // Loads the library until osmatesd answers, for 20 seconds of the welcome's clock at most.
    func waitForService() async -> Bool {
        if isServiceReady { return true }
        serviceWaitEnded = false
        let clock = clock
        let timer = Task { [weak self] in
            try? await clock.sleep(for: Self.serviceWait)
            guard !Task.isCancelled else { return }
            self?.serviceWaitEnded = true
        }
        defer { timer.cancel() }
        while !serviceWaitEnded, !Task.isCancelled {
            if await library.load(), isServiceReady {
                return true
            }
            try? await Task.sleep(for: Self.servicePoll)
        }
        return isServiceReady
    }
}
