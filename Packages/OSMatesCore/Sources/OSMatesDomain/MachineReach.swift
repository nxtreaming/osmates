import Foundation

// What Machine Settings, `vm info` and `vm_info` say a library machine reaches past its disks (ADR-0243).
public struct MachineReach: Codable, Hashable, Sendable {
    public struct Share: Codable, Hashable, Sendable {
        public var name: String
        public var readOnly: Bool

        public init(name: String, readOnly: Bool) {
            self.name = name
            self.readOnly = readOnly
        }
    }

    public struct Network: Codable, Hashable, Sendable {
        public var mode: EgressMode
        // The rules an allowlist lets out by, presets counting once each.
        public var rules: Int

        public init(mode: EgressMode, rules: Int) {
            self.mode = mode
            self.rules = rules
        }
    }

    public struct Agent: Codable, Hashable, Sendable {
        public var client: String
        public var scopes: [AgentScope]

        public init(client: String, scopes: [AgentScope]) {
            self.client = client
            self.scopes = scopes.sorted()
        }
    }

    public var shares: [Share]
    // Nil on a guest that shares no clipboard with the Mac.
    public var clipboard: ClipboardSharing?
    // Nil on a guest that takes no file dragged across its window.
    public var dragAndDrop: Bool?
    public var network: Network
    public var credentials: [String]
    public var usbDevices: [USBDeviceKey]
    public var forwards: [PortForward]
    // Nil where the reader may not see other clients' grants: an agent's session (ADR-0077 point 11).
    public var agents: [Agent]?

    public init(
        shares: [Share] = [], clipboard: ClipboardSharing? = nil, dragAndDrop: Bool? = nil,
        network: Network = Network(mode: .open, rules: 0), credentials: [String] = [], usbDevices: [USBDeviceKey] = [],
        forwards: [PortForward] = [], agents: [Agent]? = []
    ) {
        self.shares = shares
        self.clipboard = clipboard
        self.dragAndDrop = dragAndDrop
        self.network = network
        self.credentials = credentials
        self.usbDevices = usbDevices
        self.forwards = forwards
        self.agents = agents
    }

    public init(
        _ machine: some ConfigurableMachine, usbDevices: [USBDeviceKey]?, credentials: [String], agents: [Agent]?
    ) {
        let system = machine.operatingSystem
        let policy = machine.egress ?? .open
        self.init(
            shares: machine.shares.map { Share(name: $0.name, readOnly: $0.readOnly) },
            clipboard: ClipboardSharing.sharesWithTheMac(system) ? machine.clipboard : nil,
            dragAndDrop: DragAndDrop.takesFiles(system) ? machine.dragAndDrop != false : nil,
            network: Network(mode: policy.mode, rules: policy.mode == .allowlist ? policy.rules.count : 0),
            credentials: credentials, usbDevices: usbDevices ?? [], forwards: machine.forwards ?? [], agents: agents)
    }

    // Nothing crosses the machine's boundary but what its network access lets out: what an isolation leaves.
    public var isIsolated: Bool {
        shares.isEmpty && (clipboard ?? .off) == .off && dragAndDrop != true && usbDevices.isEmpty
            && forwards.isEmpty && network.mode != .open
    }

    // And its network blocked, with no credential granted.
    public var reachesNothing: Bool {
        isIsolated && network.mode == .blocked && credentials.isEmpty
    }
}

// What `osmates vm isolate` and the Machine menu's Isolate… cut, each part apart (ADR-0243).
public enum IsolationPart: String, Codable, Hashable, Sendable, CaseIterable {
    case shares, clipboard, dragAndDrop, usbDevices, forwards, network
}

// How an isolation leaves the network: blocked, or the allowlist the machine has kept as it is.
public enum IsolationNetwork: String, Codable, Hashable, Sendable, CaseIterable {
    case blocked
    case keepAllowlist = "keep-allowlist"
}

// What an isolation did to each part: cut now, cut once OSMates restarts the machine, or left as it was with why.
public struct IsolationReport: Codable, Hashable, Sendable {
    public struct Failure: Codable, Hashable, Sendable {
        public var part: IsolationPart
        public var reason: String

        public init(part: IsolationPart, reason: String) {
            self.part = part
            self.reason = reason
        }
    }

    public var machine: String
    public var cut: [IsolationPart]
    public var restartNeeded: [IsolationPart]
    public var failed: [Failure]
    public var reach: MachineReach

    public init(
        machine: String, cut: [IsolationPart] = [], restartNeeded: [IsolationPart] = [], failed: [Failure] = [],
        reach: MachineReach
    ) {
        self.machine = machine
        self.cut = cut
        self.restartNeeded = restartNeeded
        self.failed = failed
        self.reach = reach
    }
}

public enum IsolationError: Error, Hashable, Sendable, CustomStringConvertible {
    case noAllowlist(machine: String, mode: EgressMode)

    public var description: String {
        switch self {
        case .noAllowlist(let machine, let mode):
            "\(machine)'s network access is \(mode.rawValue), not an allowlist to keep; isolate it with its network "
                + "blocked, or limit it to allowed destinations first."
        }
    }
}
