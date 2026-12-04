import Foundation
import OSMatesDomain

// The run's display ports and the guest's layout the pointer maps by (ADR-0226).
struct RunnerDisplayLayout {
    var watch: DisplayLayoutWatch?
    // Where the layout the machine maps by comes from; agents' points after display 0 wait for the agent's.
    var source = DesktopLayoutSource.device
}

extension VirtualMachineRunner {
    var hasDisplayPorts: Bool {
        assignment?.spec.hasDisplayPorts == true
    }

    // At each agent connection of a machine with ports, the watch before it ends and a new one follows the agent.
    func followDisplayLayout(with agent: any GuestAgent) async {
        guard hasDisplayPorts else { return }
        let watch =
            displayLayout.watch
            ?? DisplayLayoutWatch(
                apply: { [weak self] layout, source in await self?.useDesktopLayout(layout, source: source) },
                connected: { [weak self] in await self?.connectedDisplays() ?? [0] },
                log: { [log] in log($0) })
        displayLayout.watch = watch
        await watch.follow(agent)
    }

    private func useDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) async {
        displayLayout.source = source
        try? await withRunningMachine { await $0.setDesktopLayout(layout, source: source) }
    }

    func connectedDisplays() async -> Set<Int> {
        let displays = try? await withRunningMachine { await $0.machineDisplays() }
        return Set(displays?.connected ?? [0])
    }

    // `vm set --displays N` on a running machine with ports: the first N ports, as monitors plugged in or out.
    func connectDisplays(count: Int) async throws {
        guard hasDisplayPorts else {
            throw ServiceError.settingNeedsStoppedMachine(assignment?.spec.name ?? id.description)
        }
        let ports = Set(0..<count)
        try await withRunningMachine { try await $0.setConnectedDisplays(ports) }
        await displayLayout.watch?.connectionsChanged(to: ports)
    }

    public func machineDisplays() async throws -> MachineDisplays? {
        try await withRunningMachine { await $0.machineDisplays() }
    }

    func stopDisplayLayout() async {
        await displayLayout.watch?.stop()
    }

    // An agent's point after display 0 needs the agent's layout; the person's view drops them itself.
    func refuseUnmappedDisplays(in actions: [InputAction]) throws {
        guard !displayLayout.source.takesEveryDisplay else { return }
        for action in actions {
            if let point = action.points.first(where: { $0.display != 0 }) {
                throw ServiceError.invalidInput(InputError.displayLayoutUnknown(point.display).description)
            }
        }
    }
}
