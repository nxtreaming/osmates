import Foundation
import OSMatesDomain

// The run's display ports and the guest's layout the pointer maps by (ADR-0226).
struct RunnerDisplayLayout {
    var watch: DisplayLayoutWatch?
    // Where the layout the machine maps by comes from; agents' points after display 0 wait for the agent's.
    var source = DesktopLayoutSource.device
    var layout: DesktopLayout?
}

extension VirtualMachineRunner {
    var hasDisplayPorts: Bool {
        assignment.map { $0.spec.hasDisplayPorts(on: $0.macOS) } == true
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
        displayLayout.layout = layout
        if let units = layout?.units {
            publish { $0.desktopUnits = units }
        }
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

    // An X11 desktop of several displays gives AT-SPI frames in root pixels: each box goes to the display under its
    // centre, in that display's pixels, and the tree is display 0's size (ADR-0226).
    func onDisplays(_ tree: AccessibilityTree) async -> AccessibilityTree {
        guard displayLayout.source == .agent, let layout = displayLayout.layout, layout.units == .pixels,
            layout.displays.count > 1, let bounds = layout.bounds, tree.displayWidth == bounds.width,
            tree.displayHeight == bounds.height,
            let displays = try? await machineDisplays()
        else { return tree }
        var sizes: [Int: (width: Int, height: Int)] = [:]
        for entry in displays.displays {
            if let width = entry.width, let height = entry.height {
                sizes[entry.display] = (width, height)
            }
        }
        guard let first = sizes[0] else { return tree }
        var mapped = tree
        mapped.displayWidth = first.width
        mapped.displayHeight = first.height
        mapped.elements = tree.elements.map { element in
            var element = element
            element.box = element.box.flatMap { layout.box(ofRoot: $0, pixels: { sizes[$0] }) }
            return element
        }
        return mapped
    }

    // An agent's point after display 0 needs the agent's layout, and a machine without ports takes none there; the
    // person's view drops them itself.
    func refuseUnmappedDisplays(in actions: [InputAction]) throws {
        guard !displayLayout.source.takesEveryDisplay,
            let point = actions.lazy.flatMap(\.points).first(where: { $0.display != 0 })
        else { return }
        if let assignment, !hasDisplayPorts {
            throw ServiceError.invalidInput(
                "Only display 0 takes the pointer. \(assignment.spec.oneDisplayReason(on: assignment.macOS))")
        }
        throw ServiceError.invalidInput(InputError.displayLayoutUnknown(point.display).description)
    }
}
