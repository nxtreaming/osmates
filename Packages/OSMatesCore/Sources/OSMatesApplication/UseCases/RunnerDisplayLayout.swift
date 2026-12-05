import Foundation
import OSMatesDomain

// The run's display ports and the guest's layout the pointer maps by (ADR-0226).
struct RunnerDisplayLayout {
    var watch: DisplayLayoutWatch?
    // Where the layout the machine maps by comes from; agents' points after display 0 wait for the agent's.
    var source = DesktopLayoutSource.device
    var layout: DesktopLayout?
    // Full Screen on All Displays: the ports of the screens it fills, which `vm set --displays` leaves until it ends,
    // and the Mac's arrangement of them.
    var fullScreenPorts: Set<Int>?
    var arrangement: MacArrangement?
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
        if displayLayout.watch == nil, let arrangement = displayLayout.arrangement {
            await watch.arrange(arrangement, scale: machineScale)
        }
        displayLayout.watch = watch
        await watch.follow(agent)
    }

    // Display 0's, which the machine records: a desktop in pixels takes it for every display (ADR-0226).
    private var machineScale: Int {
        assignment?.spec.display?.scale ?? 1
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

    // `vm set --displays N` on a running machine with ports: the first N ports, as monitors plugged in or out. While the
    // displays fill the Mac's screens the count waits for the end of it.
    func connectDisplays(count: Int) async throws {
        guard hasDisplayPorts else {
            throw ServiceError.settingNeedsStoppedMachine(assignment?.spec.name ?? id.description)
        }
        guard displayLayout.fullScreenPorts == nil else { return }
        try await connect(Set(0..<count))
    }

    private func connect(_ ports: Set<Int>) async throws {
        try await withRunningMachine { try await $0.setConnectedDisplays(ports) }
        await displayLayout.watch?.connectionsChanged(to: ports)
    }

    // Full Screen on All Displays: a port for each screen it fills, port 0 always among them; nil ends it, and the
    // ports go back to the machine's count, whose layout the guest arranges again (ADR-0226).
    public func connectFullScreenDisplays(_ ports: Set<Int>?) async throws {
        guard hasDisplayPorts, let spec = assignment?.spec else {
            let reason = assignment.map { $0.spec.oneDisplayReason(on: $0.macOS) } ?? .noDisplay
            throw ServiceError.invalidInput(DisplayError.countUnavailable(reason).description)
        }
        let full = ports.map { $0.union([0]).intersection(Set(DisplaySpec.indices)) }
        displayLayout.fullScreenPorts = full
        if full == nil {
            displayLayout.arrangement = nil
            await displayLayout.watch?.arrange(nil, scale: machineScale)
        }
        try await connect(full ?? Set(0..<spec.displays))
    }

    // The Mac's arrangement of the screens the displays fill, once they took their sizes there and at each change; nil
    // once their windows leave full screen, as the guest arranges again.
    public func arrangeDisplays(_ arrangement: MacArrangement?) async {
        guard hasDisplayPorts, arrangement == nil || displayLayout.fullScreenPorts != nil else { return }
        displayLayout.arrangement = arrangement
        await displayLayout.watch?.arrange(arrangement, scale: machineScale)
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
