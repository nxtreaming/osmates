import Foundation

// A network of osmatesd's that library machines name or that runs, with the library machines that name it. vmnet
// keeps nothing, so the list comes from each machine's config.json and the networks that run (ADR-0148).
public struct KnownNetwork: Codable, Hashable, Sendable {
    public var spec: NetworkSpec
    public var machines: [String]
    public var running: Bool

    public init(spec: NetworkSpec, machines: [String] = [], running: Bool = false) {
        self.spec = spec
        self.machines = machines
        self.running = running
    }

    public static func list(library: [MachineConfiguration], running: [NetworkSpec]) -> [KnownNetwork] {
        var named: [NetworkSpec: [String]] = [:]
        for configuration in library {
            if let spec = configuration.daemonNetwork {
                named[spec, default: []].append(configuration.name)
            }
        }
        let specs = Set(named.keys).union(running)
        return specs.map { spec in
            KnownNetwork(
                spec: spec,
                machines: (named[spec] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                running: running.contains(spec))
        }
        .sorted { first, second in
            switch first.spec.name.localizedStandardCompare(second.spec.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: first.spec.mode == .shared && second.spec.mode == .hostOnly
            }
        }
    }

    // The network that holds `wanted`'s name with another spec: other library machines' or one that runs. The machine's
    // own configuration never counts, so it may change its network's kind once nothing else holds the name.
    public static func taking(
        _ wanted: NetworkSpec, from machine: VirtualMachineID, library: [MachineConfiguration], running: [NetworkSpec]
    ) -> KnownNetwork? {
        let others = library.filter { $0.id != machine }
        let networks = list(library: others, running: running)
        return networks.first { $0.spec.name == wanted.name && $0.spec != wanted && !$0.machines.isEmpty }
            ?? networks.first { $0.spec.name == wanted.name && $0.spec != wanted && $0.running }
    }
}

extension KnownNetwork: CustomStringConvertible {
    // "lab (host-only: dev, web; running)", as `vm list` ends.
    public var description: String {
        let machines = machines.isEmpty ? "" : ": " + machines.joined(separator: ", ")
        return "\(spec.name) (\(spec.mode.label)\(machines)\(running ? "; running" : ""))"
    }
}

extension MachineConfiguration {
    // A network osmatesd keeps by name; nil on NAT or a network of the worker's own.
    public var daemonNetwork: NetworkSpec? {
        guard case .vmnet(let network, .daemon, _) = network else { return nil }
        return network
    }
}
