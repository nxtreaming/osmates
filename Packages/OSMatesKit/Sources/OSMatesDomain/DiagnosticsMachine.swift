import Foundation

// machine.json: the listed fields of a machine and nothing else of its configuration; a new field joins by a decision
// (ADR-0100 point 6). Never its authorized keys, user-data, Mac folders, snapshot names or screens, or an image's or a
// disc's path or name.
public struct DiagnosticsMachine: Encodable, Hashable, Sendable {
    public struct Image: Encodable, Hashable, Sendable {
        public var name: String
        public var digest: String?
        public var build: String?
        public var format: String?
        // A URL's host; a file's name is not kept.
        public var host: String?
    }

    public struct Agent: Encodable, Hashable, Sendable {
        public var version: String?
        public var build: String?
        public var failedUpdate: String?
        public var problem: String?
    }

    public struct Guest: Encodable, Hashable, Sendable {
        public var operatingSystem: String
        public var kernel: String
    }

    public struct Session: Encodable, Hashable, Sendable {
        public var isGraphical: Bool
        public var showsLoginScreen: Bool
        public var isLocked: Bool?
    }

    public struct Share: Encodable, Hashable, Sendable {
        public var readOnly: Bool
    }

    public struct Forward: Encodable, Hashable, Sendable {
        public var transport: String
        public var hostPort: UInt16
        public var guestPort: UInt16
    }

    public struct Snapshot: Encodable, Hashable, Sendable {
        public var id: String
        public var createdAt: Date
        public var origin: String
        public var includesMemory: Bool
        public var isKept: Bool
        public var hostBuild: String?
        public var hardware: MachineHardware
    }

    public var id: String
    public var name: String
    public var system: String?
    public var engine: String?
    public var cpuCount: Int?
    public var memorySize: UInt64?
    public var diskSize: UInt64?
    public var diskUsage: DiskUsage?
    public var display: DisplaySpec?
    public var network: String?
    public var macAddress: String?
    public var image: Image?
    public var shares: [Share]
    public var clipboard: String?
    public var shortcuts: String?
    public var processor: ProcessorModel?
    public var snapshotPolicy: SnapshotPolicy?
    public var recording: String?
    public var forwards: [Forward]
    public var preset: String?
    public var hasWorkspace: Bool
    // Whether drive 1 holds a disc (ADR-0152).
    public var hasDisc: Bool?
    public var partitionGrowth: UInt64?
    // The Windows driver set's id and each step's result, and a set a revert undid (ADR-0114).
    public var windowsDrivers: String?
    public var windowsDriverResults: [String]?
    public var windowsDriversUndone: String?
    public var firstAgentAnswer: Date?
    public var lastBuild: AppBuild?
    public var isEphemeral: Bool?
    public var origin: String?
    public var creator: String?
    public var state: String
    public var detail: String?
    public var agent: Agent?
    public var guest: Guest?
    public var session: Session?
    public var leaseHolder: String?
    public var snapshots: [Snapshot]

    public init(_ info: MachineInfo) {
        let configuration = info.configuration
        id = info.status.id.description
        name = info.status.name
        system = configuration?.operatingSystem.rawValue
        engine = configuration?.engine.rawValue
        cpuCount = configuration?.cpuCount
        memorySize = configuration?.memorySize
        diskSize = configuration?.diskSize
        diskUsage = info.disk
        display = configuration?.display ?? info.status.display
        switch configuration?.network {
        case .nat: network = "nat"
        case .vmnet(let spec, _, _): network = "vmnet \(spec.mode.rawValue)"
        case nil: network = nil
        }
        macAddress = configuration?.network?.macAddress.description
        image = configuration?.source.map { source in
            Image(
                name: source.image, digest: source.digest, build: source.build, format: source.format?.rawValue,
                host: source.location.flatMap { URL(string: $0)?.host() })
        }
        shares = (configuration?.shares ?? []).map { Share(readOnly: $0.readOnly) }
        clipboard = configuration?.clipboard.rawValue
        shortcuts = configuration?.shortcuts?.rawValue
        processor = configuration?.processor
        snapshotPolicy = configuration?.snapshotPolicy
        recording = configuration?.recording?.rawValue
        forwards = (configuration?.forwards ?? []).map {
            Forward(transport: $0.transport.rawValue, hostPort: $0.hostPort, guestPort: $0.guestPort)
        }
        preset = configuration?.preset?.rawValue
        hasWorkspace = configuration?.workspace != nil
        hasDisc = (info.discDrives?.first.map { $0.disc != nil }) ?? configuration.map { $0.disc != nil }
        partitionGrowth = configuration?.partitionGrowth?.diskSize
        windowsDrivers = configuration?.windowsDrivers?.set
        windowsDriverResults = configuration?.windowsDrivers?.results.map(\.spoken)
        windowsDriversUndone = configuration?.windowsDriversUndone
        firstAgentAnswer = configuration?.firstAgentAnswer
        lastBuild = configuration?.lastBuild
        isEphemeral = configuration?.isEphemeral
        origin = configuration?.origin.map { $0.machine.description }
        creator = configuration?.creator
        state = info.status.state.rawValue
        detail = info.status.detail
        agent = info.agent.map { status in
            Agent(
                version: status.identity?.version, build: status.identity?.build.short,
                failedUpdate: status.identity?.failedUpdate?.reason, problem: status.problem?.description)
        }
        guest = info.agent?.guest.map { Guest(operatingSystem: $0.operatingSystem, kernel: $0.kernel) }
        session = info.agent?.session.map {
            Session(isGraphical: $0.isGraphical, showsLoginScreen: $0.showsLoginScreen, isLocked: $0.isLocked)
        }
        leaseHolder = info.control?.holder.name
        snapshots = info.snapshots.map { snapshot in
            Snapshot(
                id: snapshot.id.uuidString, createdAt: snapshot.createdAt, origin: snapshot.origin.kind.rawValue,
                includesMemory: snapshot.includesMemory, isKept: snapshot.isKept, hostBuild: snapshot.hostBuild,
                hardware: snapshot.hardware)
        }
    }
}
