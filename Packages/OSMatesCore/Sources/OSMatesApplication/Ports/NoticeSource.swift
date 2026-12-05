import Foundation
import OSMatesDomain

// What `Notices` reads of osmatesd's machines, creations and library volume (ADR-0110).
public protocol NoticeSource: Sendable {
    // Library machines and installations whose worker osmatesd runs, not machines from spec files.
    func machines() async -> [NoticeMachine]
    func creations() async -> [NoticeCreation]
    // The library volume's name and its free space without what macOS may purge, as the pause reads it (ADR-0073).
    func freeSpace() async throws -> VolumeSpace
}

public struct NoticeMachine: Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    public var state: VirtualMachineState
    public var pauseReason: PauseReason?
    // A creation's installation, or macOS installing an update OSMates started (ADR-0133).
    public var isInstalling: Bool
    // The agent's client that made it; nil for the person's (ADR-0077 point 4).
    public var creator: String?
    public var hasDisplay: Bool
    public var worker: Int32?
    // Its watchdog restarts it, so a hang is told only when the watchdog leaves it stopped (ADR-0158).
    public var watchdog: Bool
    // The guest's memory, which the Mac's memory notice names; nil for an installation (ADR-0170).
    public var memorySize: UInt64?

    public init(
        id: VirtualMachineID, name: String, state: VirtualMachineState, pauseReason: PauseReason? = nil,
        isInstalling: Bool = false, creator: String? = nil, hasDisplay: Bool = true, worker: Int32? = nil,
        watchdog: Bool = false, memorySize: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.pauseReason = pauseReason
        self.isInstalling = isInstalling
        self.creator = creator
        self.hasDisplay = hasDisplay
        self.worker = worker
        self.watchdog = watchdog
        self.memorySize = memorySize
    }

    // The pause guards the volume's room (ADR-0046, ADR-0073); the person's, the TPM's and any other pause do not.
    public var isPausedForRoom: Bool {
        switch pauseReason {
        case .volumeFull, .volumeLow: true
        default: false
        }
    }
}

// A recorded creation, with what its template says: the system a ready notice names and the file its Resume takes.
// `startsMachine` is a creation osmatesd starts the machine of once it is ready (ADR-0232).
public struct NoticeCreation: Hashable, Sendable {
    public var id: VirtualMachineID
    public var startedAt: Date
    public var creator: String?
    public var system: GuestOperatingSystem
    public var file: InstallationFileKind?
    public var startsMachine: Bool

    public init(
        id: VirtualMachineID, startedAt: Date, creator: String? = nil, system: GuestOperatingSystem = .linux,
        file: InstallationFileKind? = nil, startsMachine: Bool = false
    ) {
        self.id = id
        self.startedAt = startedAt
        self.creator = creator
        self.system = system
        self.file = file
        self.startsMachine = startsMachine
    }

    public var kind: CreationKind {
        if file == .machine { return .imported }
        return system == .linux || system == .freeBSD ? .downloaded : .installed(system)
    }
}
