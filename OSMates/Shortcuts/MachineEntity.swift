import AppIntents
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// By its identifier, so a saved shortcut follows a rename (ADR-0180).
struct MachineEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Machine", numericFormat: "\(placeholder: .int) machines")
    static let defaultQuery = MachineQuery()

    let id: String
    private let subtitle: String
    private let symbolName: String

    @Property(title: "Name") var name: String
    @Property(title: "System") var system: MachineSystem
    // Nil only for a creation, which the query does not list.
    @Property(title: "State") var state: MachineState?

    init(_ machine: LibraryEntry) {
        id = machine.id.description
        subtitle = ShortcutWords.subtitle(of: machine)
        symbolName = ShortcutWords.symbolName(of: machine)
        name = machine.name
        system = MachineSystem(ShortcutSystem(machine))
        state = ShortcutState(machine).map(MachineState.init)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: IntentRun.words(name), subtitle: IntentRun.words(subtitle),
            image: DisplayRepresentation.Image(systemName: symbolName))
    }

    func machineID() throws -> VirtualMachineID {
        guard let machine = VirtualMachineID(id) else { throw IntentFailure(.notInLibrary) }
        return machine
    }
}

// Find Machines offers a picker for each. App Intents' metadata takes only literal words, so these repeat the library's,
// which ShortcutWordsTests pin.
enum MachineSystem: String, AppEnum {
    case linux, macOS, windows, freeBSD, unknown

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "System")
    static let caseDisplayRepresentations: [MachineSystem: DisplayRepresentation] = [
        .linux: "Linux",
        .macOS: "macOS",
        .windows: "Windows",
        .freeBSD: "FreeBSD",
        .unknown: "Unknown system",
    ]

    init(_ system: ShortcutSystem) {
        self =
            switch system {
            case .linux: .linux
            case .macOS: .macOS
            case .windows: .windows
            case .freeBSD: .freeBSD
            case .unknown: .unknown
            }
    }
}

enum MachineState: String, AppEnum {
    case waitingToStart, starting, running, paused, shuttingDown, stopped, failed, suspended, offline

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "State")
    static let caseDisplayRepresentations: [MachineState: DisplayRepresentation] = [
        .waitingToStart: "Waiting to Start",
        .starting: "Starting",
        .running: "Running",
        .paused: "Paused",
        .shuttingDown: "Shutting Down",
        .stopped: "Stopped",
        .failed: "Failed",
        .suspended: "Suspended",
        .offline: "Offline",
    ]

    init(_ state: ShortcutState) {
        self =
            switch state {
            case .waitingToStart: .waitingToStart
            case .starting: .starting
            case .running: .running
            case .paused: .paused
            case .shuttingDown: .shuttingDown
            case .stopped: .stopped
            case .failed: .failed
            case .suspended: .suspended
            case .offline: .offline
            }
    }
}

// Shortcuts makes Find Machines from it, with filters by name, system and state.
struct MachineQuery: EnumerableEntityQuery, EntityStringQuery {
    static let findIntentDescription: IntentDescription? = IntentDescription(
        "Finds machines of your OSMates library by name, system or state.")
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Dependency private var shortcuts: MachineShortcuts

    func entities(for identifiers: [MachineEntity.ID]) async throws -> [MachineEntity] {
        try await IntentRun.entities {
            try await shortcuts.machines(for: identifiers.compactMap(VirtualMachineID.init))
        }
    }

    func suggestedEntities() async throws -> [MachineEntity] {
        try await IntentRun.entities { try await shortcuts.suggestedMachines() }
    }

    func allEntities() async throws -> [MachineEntity] {
        try await IntentRun.entities { try await shortcuts.machines() }
    }

    func entities(matching string: String) async throws -> [MachineEntity] {
        try await IntentRun.entities { try await shortcuts.machines(matching: string) }
    }
}
