import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The welcome sheet on the library window: the background service, a first machine in one click, agents and what
// OSMates sends. It yields to the library's other sheets and comes back after them (ADR-0106).
@MainActor
@Observable
public final class WelcomeModel {
    // Sparkle's automatic checks, which only official builds have.
    public struct UpdateChecks {
        public var isOn: @MainActor () -> Bool
        public var set: @MainActor (Bool) -> Void
        // Neither the person nor a profile chose.
        public var isUnchosen: @MainActor () -> Bool

        public init(
            isOn: @escaping @MainActor () -> Bool, set: @escaping @MainActor (Bool) -> Void,
            isUnchosen: @escaping @MainActor () -> Bool
        ) {
            self.isOn = isOn
            self.set = set
            self.isUnchosen = isUnchosen
        }
    }

    public enum FirstMachine: Hashable, Sendable {
        // osmatesd is not registered or has not answered yet.
        case waitingForService
        // The service part above explains it.
        case serviceProblem
        case unavailable(Explanation)
        case offer(name: String, template: MachineTemplate)
    }

    public private(set) var isCreating = false
    // Why the click made no machine: the form's problems, the room or the creation's failure.
    public private(set) var refusal: Explanation?
    private var isOpen: Bool

    private let library: LibraryModel
    private let registration: ServiceRegistration
    private let preference: WelcomePreference
    private let defaultUser: String
    private let availableKeys: @MainActor () -> [String]
    private let updates: UpdateChecks?

    // `availableKeys` reads ~/.ssh at the click; `updates` is nil in a build without Sparkle.
    public init(
        library: LibraryModel, registration: ServiceRegistration, preference: WelcomePreference, defaultUser: String,
        availableKeys: @escaping @MainActor () -> [String], updates: UpdateChecks?
    ) {
        self.library = library
        self.registration = registration
        self.preference = preference
        self.defaultUser = defaultUser
        self.availableKeys = availableKeys
        self.updates = updates
        isOpen = preference.isPending
    }

    // A hide while another sheet, the update or a question is up leaves it pending.
    public func isPresented(blocked: Bool) -> Bool {
        isOpen && !blocked
    }

    // Help > Welcome to OSMates.
    public func reopen() {
        refusal = nil
        isOpen = true
    }

    // The person comes back from System Settings with the sheet up, or opens it; Sparkle checks once it says so.
    public func appeared() {
        registration.refresh()
        if let updates, updates.isUnchosen() {
            updates.set(true)
        }
    }

    // A copy on a read-only volume welcomes again from Applications.
    public func close() {
        isOpen = false
        if !registration.isOnReadOnlyVolume {
            preference.markShown()
        }
    }

    // Nothing goes online before the click: the offer has the template's own figures.
    public var firstMachine: FirstMachine {
        if registration.problem != nil {
            return .serviceProblem
        }
        guard registration.isEnabled, let status = library.status, let template = defaultTemplate else {
            return .waitingForService
        }
        guard status.host.virtualizationIsSupported else {
            return .unavailable(HostCapacity.virtualizationUnavailable)
        }
        return .offer(
            name: MachineCreatorModel.suggestedName(for: template, avoiding: library.takenNames), template: template)
    }

    private var defaultTemplate: MachineTemplate? {
        library.templates.first { $0.id == GuestImage.defaultID }
    }

    public var createsByDefault: Bool { library.isEmpty }

    // A problem, or a registration the person undid; the first run registers by itself (design 2.5).
    public var showsService: Bool {
        registration.problem != nil || (!registration.isEnabled && !registration.isRegistering)
    }

    // The creator needs osmatesd's answer.
    public var canChooseAnotherSystem: Bool {
        library.status != nil && !isCreating
    }

    public var updateChecksAvailable: Bool { updates != nil }

    // Written as it changes, as Settings > Updates does.
    public var checksForUpdates: Bool {
        get { updates?.isOn() ?? false }
        set { updates?.set(newValue) }
    }

    // New Machine…'s rules, defaults and room check for the default image; the library starts the machine once it is
    // made. Without room or with a problem, nothing starts and the sheet stays. A close while the room is measured
    // ends the click.
    @discardableResult
    public func createFirstMachine() async -> Bool {
        guard !isCreating, case .offer(_, let template) = firstMachine,
            let creator = library.makeCreator(defaultUser: defaultUser, availableKeys: availableKeys()),
            let choice = creator.choices.first(where: { $0.template.id == template.id && !$0.takesFile })
        else { return false }
        isCreating = true
        defer { isCreating = false }
        refusal = nil
        creator.choose(choice)
        await creator.estimateNow()
        guard isOpen else { return false }
        guard creator.canCreate else {
            refusal = Self.refusal(of: creator)
            return false
        }
        guard let job = await creator.create() else {
            refusal = creator.failure.map(Explanation.init)
            return false
        }
        library.startWhenCreated(job.machine)
        close()
        await library.creationStarted(job)
        return true
    }

    private static func refusal(of creator: MachineCreatorModel) -> Explanation? {
        if let failure = creator.estimateFailure {
            return Explanation(failure)
        }
        let errors = creator.problems.filter { $0.severity == .error }
        if !errors.isEmpty {
            return Explanation(problem: errors.map(\.description).joined(separator: " "))
        }
        guard let estimate = creator.estimate, !estimate.isEnough else { return nil }
        return ServiceError.insufficientSpace(
            needed: estimate.needed, available: estimate.available, volume: estimate.volumeName, purpose: .creation
        ).explanation
    }
}
