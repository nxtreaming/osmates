import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout

// An accelerated run's displays as ports of its GPU, as on the engine (ADR-0226): which have a monitor, the desktop's
// layout the agent's tablet maps by, and each display after the first in a window of its own, with a stream of its
// scanout for screenshots and waits at the size the guest set it up at. Display 0 is the machine window's, which
// `VirtualizationMachine` keeps.
@MainActor
final class ScanoutPorts {
    @MainActor
    final class Port {
        let index: Int
        let view: AcceleratedDisplayView
        let stream: DisplayStream
        // The size the guest set the scanout up at, nil before it did; the scale the host last gave it.
        var shown: (width: Int, height: Int)?
        var scale: Int
        var isConnected: Bool
        var sizeWatchers: [@MainActor (DisplaySpec) -> Void] = []
        var connectionWatchers: [@MainActor (Bool) -> Void] = []

        init(index: Int, view: AcceleratedDisplayView, stream: DisplayStream, scale: Int, isConnected: Bool) {
            self.index = index
            self.view = view
            self.stream = stream
            self.scale = scale
            self.isConnected = isConnected
        }

        var spec: DisplaySpec? {
            shown.map { DisplaySpec(width: $0.width, height: $0.height, scale: scale) }
        }
    }

    let gpu: any AcceleratedDisplay
    let count: Int
    private(set) var connected: Set<Int>
    private var reported: DesktopLayout?
    private(set) var source = DesktopLayoutSource.device
    private var ports: [Int: Port] = [:]

    // `count` ports, the first `connected` with a monitor; each later one's view sends the person's pointer as the
    // window's input, as display 0's does.
    init(
        gpu: any AcceleratedDisplay, count: Int, connected: Int, display: DisplaySpec, machine: String,
        cursorShapes: GuestCursorShapes, timing: DisplayStream.Timing = DisplayStream.Timing(),
        input: @escaping @Sendable (WindowInput) -> Void
    ) {
        self.gpu = gpu
        self.count = max(count, 1)
        self.connected = Set(0..<min(max(connected, 1), self.count))
        for index in 1..<self.count {
            let inputView = AcceleratedInputView(
                index: index, shown: nil, cursorShapes: cursorShapes, input: input)
            let scanout = gpu.gpu.scanout(index)
            let view = AcceleratedDisplayView(inputView, source: scanout)
            let stream = DisplayStream(
                view: view, width: display.width, height: display.height, machine: machine,
                sources: .scanout(scanout), timing: timing)
            ports[index] = Port(
                index: index, view: view, stream: stream, scale: display.scale,
                isConnected: self.connected.contains(index))
        }
    }

    func port(_ index: Int) -> Port? {
        ports[index]
    }

    // MARK: - Windows

    // A source for each display after the first, which the worker opens a window for once the guest sets it up while
    // its port has a monitor.
    var windowSources: [DisplayWindowSource] {
        ports.keys.sorted().compactMap { index in
            guard let port = ports[index] else { return nil }
            let input = port.view.input
            return DisplayWindowSource(
                index: index, view: port.view, focusView: input, hooks: input.hooks,
                showsMacPointer: { input.showsMacPointer = $0 },
                takesPointer: { input.takesPointer },
                follow: { [weak self] shown in
                    MainActor.assumeIsolated { self?.watchSize(of: index, shown) }
                },
                followConnection: { [weak self] changed in
                    MainActor.assumeIsolated { self?.watchConnection(of: index, changed) }
                })
        }
    }

    private func watchSize(of index: Int, _ shown: @escaping @MainActor (DisplaySpec) -> Void) {
        guard let port = ports[index] else { return }
        port.sizeWatchers.append(shown)
        if let spec = port.spec {
            shown(spec)
        }
    }

    private func watchConnection(of index: Int, _ changed: @escaping @MainActor (Bool) -> Void) {
        guard let port = ports[index] else { return }
        port.connectionWatchers.append(changed)
        changed(port.isConnected)
    }

    // The guest set a scanout up at a size, or turned it off; on the main actor, in the renderer's order.
    func scanoutChanged(_ index: Int, to shown: GPUScanout?) {
        guard let port = ports[index], let shown else { return }
        let size = (width: Int(shown.rectangle.width), height: Int(shown.rectangle.height))
        guard size.width >= 1, size.height >= 1, port.shown.map({ $0 != size }) ?? true else { return }
        port.shown = size
        port.stream.reconfigurationEnded(width: size.width, height: size.height)
        guard let spec = port.spec else { return }
        port.view.input.shown = spec
        for watcher in port.sizeWatchers {
            watcher(spec)
        }
    }

    // MARK: - Connections

    // Port 0 stays; the views know first, so that the guest's set-up of a port finds it connected. A port that changes
    // forgets its size, so that the guest's next set-up opens its window again.
    func connect(_ wanted: Set<Int>) {
        let wanted = wanted.filter { (0..<count).contains($0) }.union([0])
        connected = wanted
        for (index, port) in ports where port.isConnected != wanted.contains(index) {
            port.isConnected = wanted.contains(index)
            port.shown = nil
            for watcher in port.connectionWatchers {
                watcher(port.isConnected)
            }
        }
        gpu.setConnections(wanted) {}
    }

    // MARK: - The desktop's layout

    func setDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) {
        reported = layout
        self.source = layout == nil && source == .agent ? .device : source
    }

    // Each display's view shows the Mac's arrow where the guest takes no pointer through it: none before the agent
    // opened its tablet, and after the first none before it reported the layout (ADR-0175).
    func followPointerAccess(display0: AcceleratedInputView?, tabletOpen: Bool) {
        display0?.setPointerAccess(tabletOpen ? .takes : .everyDisplayWaitsForAgent)
        for (index, port) in ports {
            let access: DisplayPointerAccess =
                switch source {
                case _ where !tabletOpen: .everyDisplayWaitsForAgent
                case .agent where connected.contains(index) && reported?.display(index) != nil: .takes
                case .agent, .device: .waitsForAgent
                case .unreadable: .desktopUnreadable
                }
            port.view.input.setPointerAccess(access)
        }
    }

    // Display 0 at `first`, the others at the size the guest set them up at, on the agent's layout, else the device's
    // guess, which display 0 alone goes by.
    func tabletMap(first: (width: Int, height: Int)) -> TabletMap {
        let sizes = sizes(first: first)
        if let reported, source.takesEveryDisplay {
            return TabletMap(sizes: sizes, layout: reported, takesEveryDisplay: true)
        }
        return TabletMap(sizes: sizes, layout: guessedLayout(sizes: sizes), takesEveryDisplay: false)
    }

    private func sizes(first: (width: Int, height: Int)) -> [Int: (width: Int, height: Int)] {
        var sizes: [Int: (width: Int, height: Int)] = [0: first]
        for (index, port) in ports where connected.contains(index) {
            if let shown = port.shown {
                sizes[index] = shown
            }
        }
        return sizes
    }

    private func guessedLayout(sizes: [Int: (width: Int, height: Int)]) -> DesktopLayout? {
        let placements = gpu.gpu.placements.filter { sizes[$0.display] != nil }
        guard placements.count > 1 else { return nil }
        return DesktopLayout.guessed(from: placements)
    }

    // Each port's connection, size, place and the guest's cursor on it, display 0 at `first`.
    func machineDisplays(first: DisplaySpec, tabletOpen: Bool) -> MachineDisplays {
        let sizes = sizes(first: (first.width, first.height))
        let layout = source.takesEveryDisplay ? reported : guessedLayout(sizes: sizes)
        let entries = (0..<count).map { index in
            let port = ports[index]
            let size: (width: Int, height: Int)? = index == 0 ? (first.width, first.height) : port?.shown
            let cursor = gpu.gpu.pointer(onScanout: index).map { DisplayPoint(x: $0.x, y: $0.y, display: index) }
            return MachineDisplays.Entry(
                display: index, connected: connected.contains(index), width: size?.width, height: size?.height,
                scale: index == 0 ? first.scale : port?.scale ?? first.scale,
                place: layout?.display(index).map(MachineDisplays.Place.init),
                guestCursor: size == nil ? nil : cursor,
                takesPointer: index == 0 ? tabletOpen : port?.view.input.takesPointer == true)
        }
        return MachineDisplays(displays: entries, source: source, units: layout?.units, desktop: layout?.desktop)
    }

    func stop() {
        for port in ports.values {
            port.view.stop()
        }
    }
}
