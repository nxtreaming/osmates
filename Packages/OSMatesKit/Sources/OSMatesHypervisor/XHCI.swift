import Foundation
import Synchronization
import os

// An xHCI 1.2 controller with USB 2.0 and USB 3.0 root hub ports and one interrupter; section numbers are the
// specification's.
final class XHCIController: PCIFunction, StatefulDevice, @unchecked Sendable {
    // `state`, `devices`, `stopped`, `checks` and `linkLines` are guarded by `registers`.
    // The ports of OSMates' own devices for the machine's life: the keyboard 1, the tablet 2, the serial port 3, discs 4
    // to 8, sound 9 (ADR-0099) and the mouse 10 (ADR-0113).
    static let builtInPortCount = 10
    // OSMates' own devices that come and go with a setting, each on a USB 2.0 port of its own: the camera 11
    // (ADR-0198) and the security key 12.
    static let cameraPort = 11
    static let securityKeyPort = 12
    static let switchedPorts = cameraPort...securityKeyPort
    // The Mac's devices come and go on ports of their own: low, full and high speed ones on USB 2.0 ports, SuperSpeed
    // ones on USB 3.0 ports (ADR-0192).
    static let passthroughPorts = 13...20
    static let superSpeedPorts = 21...28
    static let portCount = superSpeedPorts.upperBound
    static let slotCount = 32
    private static let operational: UInt64 = 0x40
    private static let ports: UInt64 = 0x440
    private static let runtime: UInt64 = 0x1000
    private static let doorbells: UInt64 = 0x2000
    // Event ring segments at most, as the power of two that HCSPARAMS2 gives.
    private static let segmentTableMax = 4
    // TRBs one doorbell, port resume, wake or scheduled check fetches at most, Link TRBs among them, so that a ring that
    // loops or a TD that spans RAM holds a vCPU and `registers` only briefly.
    private static let trbLimit = 1 << 16
    // A bulk or interrupt TD moves in parts of this size, a multiple of every packet size, however large it is.
    private static let transferPart = 1 << 20
    // How long a device waits on an idle bus before it signals resume (USB 2.0, 7.1.7.7: TWTRSM).
    static let wakeDelay = Duration.milliseconds(5)
    // A check that finds the guest's counter where it was when the check was asked for comes back this much later.
    static let heldRecheck = Duration.milliseconds(50)
    // Lines about the ports' links a minute, so that a guest that suspends its ports in a loop cannot fill the log.
    static let linesPerMinute = 16
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    private let registers = NSLock()
    private var state: State
    private let memory: GuestMemory
    // What each port has: OSMates' own devices for the machine's life, the Mac's while they are plugged in.
    private var devices: [(any USBDevice)?]
    // The device each switched port takes while its setting is on.
    private let switchedDevices: [Int: any USBDevice]
    private let isochronousDevices: [any USBIsochronousDevice]
    // Set once in `init`; nil where a test moves isochronous data itself.
    private var scheduler: IsochronousScheduler?
    // The guest's counter, which stands still while the machine holds the guest.
    private let guestClock: @Sendable () -> Duration
    private let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
    private let notice: @Sendable (String) -> Void
    // The machine is torn down, and guest memory goes with it.
    private var stopped = false
    // Checks scheduled and not yet run; only a check clears its own mark, so each waits at most once.
    private var checks: Set<Check> = []
    private var linkLines = LinkLines()
    // While the machine is saved, devices' wakes and the checks that come due wait (ADR-0064).
    private var isQuiesced = false
    private var deferredWakes: Set<Int> = []
    private var deferredChecks: Set<Check> = []

    // OSMates' own `devices` by port from 1, nil for an empty one, and by port those that come and go on the switched
    // ports, which start out empty; an `expressEndpoint` has D3hot and PME (ADR-0178).
    init(
        memory: GuestMemory, devices: [(any USBDevice)?], switched: [Int: any USBDevice] = [:],
        interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void,
        guestClock: @escaping @Sendable () -> Duration,
        after: (@Sendable (Duration, @escaping @Sendable () -> Void) -> Void)? = nil,
        notice: (@Sendable (String) -> Void)? = nil, isochronousThread: Bool = true, expressEndpoint: Bool = false
    ) {
        precondition(devices.count <= Self.builtInPortCount)
        precondition(switched.keys.allSatisfy(Self.switchedPorts.contains))
        switchedDevices = switched
        self.memory = memory
        self.devices = devices + Array(repeating: nil, count: Self.portCount - devices.count)
        isochronousDevices = devices.compactMap { $0 as? any USBIsochronousDevice }
        self.guestClock = guestClock
        let queue = DispatchQueue(label: "com.osmates.hypervisor.xhci.wake")
        self.after =
            after ?? { delay, work in
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay / .nanoseconds(1))), execute: work)
            }
        self.notice = notice ?? { Self.logger.notice("\($0, privacy: .public)") }
        state = State(ports: [])
        super.init(
            vendor: DeviceIdentifiers.xhci.vendor, device: DeviceIdentifiers.xhci.device, classCode: 0x0C_0330,
            bars: [0: BAR(size: 0x4000, is64Bit: true)],
            messageTable: MessageTable(bar: 0, table: 0x3000, pending: 0x3800, vectors: 1),
            capabilities: expressEndpoint ? [.express(rootPort: false), .powerManagement] : [],
            interruptLine: interruptLine,
            sendMessage: sendMessage)
        registers.withLock { resetController() }
        for (index, device) in self.devices.enumerated() {
            device?.connect { [weak self] in self?.wake(port: index + 1) }
        }
        if isochronousThread {
            scheduler = IsochronousScheduler(guestClock: guestClock) { [weak self] in self?.serviceIsochronous() }
        }
    }

    // The keyboard, the tablet and the serial port, then discs from port 4, where Windows Setup's boot option looks for
    // the first (ADR-0051), and the trailing devices up to port builtInPortCount: sound on port 9 (ADR-0099) and the
    // mouse on port 10 (ADR-0113).
    static func ports(fixed: [any USBDevice], discs: [any USBDevice], trailing: [any USBDevice]) throws
        -> [(any USBDevice)?]
    {
        let room = builtInPortCount - fixed.count - trailing.count
        guard discs.count <= room else { throw HypervisorError.unsupported("more than \(room) optical discs") }
        let empty = [(any USBDevice)?](repeating: nil, count: room - discs.count)
        return fixed.map { Optional($0) } + discs.map { Optional($0) } + empty + trailing.map { Optional($0) }
    }

    override func resetDevice() {
        registers.withLock { resetController() }
    }

    // Before guest memory goes: from here on no device wake or check writes to it, and the devices' readers end.
    func stop() {
        let devices = registers.withLock {
            stopped = true
            return self.devices
        }
        scheduler?.stop()
        for device in devices {
            device?.stop()
        }
    }

    // MARK: - Hot plug (ADR-0192)

    enum PlugRefusal: Error, Equatable {
        // Every port of the device's kind has one.
        case full
        // The controller stopped, or is saved, which nothing may write guest memory during (ADR-0064).
        case notNow
    }

    // Puts a device of the Mac's on the first free port of its kind, as a device plugged in, and returns the port.
    func plug(_ device: any USBDevice, superSpeed: Bool) throws(PlugRefusal) -> Int {
        let ports = superSpeed ? Self.superSpeedPorts : Self.passthroughPorts
        let plugged = registers.withLock { () -> Result<Int, PlugRefusal> in
            guard !stopped, !isQuiesced else { return .failure(.notNow) }
            guard let port = ports.first(where: { devices[$0 - 1] == nil }) else { return .failure(.full) }
            devices[port - 1] = device
            device.connect { [weak self] in self?.wake(port: port) }
            state.ports[port - 1] =
                state.ports[port - 1] & (PortStatus.wakeEnables | PortStatus.changes)
                | Self.connected(port: port, speed: device.speed)
            connectionChanged(port, wakeEnable: PortStatus.wakeOnConnect)
            updateInterrupt()
            return .success(port)
        }
        return try plugged.get()
    }

    // Puts the device of a switched port on it, as a device plugged in, when it is not there already.
    func plug(switchedPort port: Int) throws(PlugRefusal) {
        guard let device = switchedDevices[port] else { return }
        let plugged = registers.withLock { () -> Result<Void, PlugRefusal> in
            guard !stopped, !isQuiesced else { return .failure(.notNow) }
            guard devices[port - 1] == nil else { return .success(()) }
            devices[port - 1] = device
            device.reset()
            device.connect { [weak self] in self?.wake(port: port) }
            state.ports[port - 1] =
                state.ports[port - 1] & (PortStatus.wakeEnables | PortStatus.changes)
                | Self.connected(port: port, speed: device.speed)
            connectionChanged(port, wakeEnable: PortStatus.wakeOnConnect)
            updateInterrupt()
            return .success(())
        }
        try plugged.get()
    }

    func isPlugged(port: Int) -> Bool {
        registers.withLock { devices.indices.contains(port - 1) && devices[port - 1] != nil }
    }

    // Takes the device off its port, as a device unplugged, and returns it for the caller to stop. The slot that
    // addressed it stays until software disables it, and its transfers reach nothing.
    func unplug(port: Int) -> (any USBDevice)? {
        guard Self.comesAndGoes(port) else { return nil }
        return registers.withLock {
            guard let device = devices[port - 1] else { return nil }
            devices[port - 1] = nil
            // Guest memory may be gone, and nothing more reaches the guest.
            guard !stopped else { return device }
            state.suspendedAt[port - 1] = nil
            state.owners[port - 1] = nil
            state.ports[port - 1] =
                state.ports[port - 1] & (PortStatus.wakeEnables | PortStatus.changes) | PortStatus.power
                | LinkState.rxDetect << 5
            connectionChanged(port, wakeEnable: PortStatus.wakeOnDisconnect)
            updateInterrupt()
            return device
        }
    }

    // A port whose device may leave while the machine runs.
    static func comesAndGoes(_ port: Int) -> Bool {
        switchedPorts.contains(port) || passthroughPorts.contains(port) || superSpeedPorts.contains(port)
    }

    // With `registers` held: CSC and its event, and a PME for a guest that sleeps and asked to wake on it (4.15.2.3).
    private func connectionChanged(_ port: Int, wakeEnable: UInt32) {
        notifyPort(port, PortStatus.connectChange)
        if state.ports[port - 1] & wakeEnable != 0 {
            wakeTheSystem(for: port)
        }
    }

    // MARK: - Saved state (ADR-0064)

    // Nothing touches guest memory or interrupts from here until `resume`, which serves what came meanwhile.
    func quiesce() {
        registers.withLock { isQuiesced = true }
    }

    func resume() {
        registers.withLock {
            isQuiesced = false
            guard !stopped else { return }
            let (wakes, due) = (deferredWakes, deferredChecks)
            deferredWakes = []
            deferredChecks = []
            for port in wakes.sorted() {
                serveWake(port)
            }
            for check in due {
                perform(check)
            }
            armWrap()
            updateInterrupt()
            // The scheduler parked while the machine was saved.
            scheduler?.wake()
        }
    }

    struct SavedRing: Codable, Equatable, Sendable {
        var dequeue: UInt64
        var cycle: Bool
    }

    struct SavedEndpoint: Codable, Equatable, Sendable {
        var number: Int
        var state: UInt32
        var ring: SavedRing
        var progress: Int
        var isWaiting: Bool
        var interval: Duration?
        var due: Duration?
        var type: UInt32
        var maxPayload: Int
        var isochronous: SavedIsochronous?
    }

    // The TDs judged from the dequeue pointer on, in order, and the last one's target (ADR-0099).
    struct SavedIsochronous: Codable, Equatable, Sendable {
        var interval: Int
        var judged: [IsochronousSchedule.Placement]
        var last: Int64?
    }

    struct SavedSlot: Codable, Equatable, Sendable {
        var id: Int
        var port: Int
        var context: UInt64
        var endpoints: [SavedEndpoint]
    }

    struct SavedEvent: Codable, Equatable, Sendable {
        var parameter: UInt64
        var status: UInt32
        var control: UInt32
        var interrupt: Bool
    }

    struct SavedSegment: Codable, Equatable, Sendable {
        var base: UInt64
        var size: Int
    }

    struct SavedEventRing: Codable, Equatable, Sendable {
        var segments: [SavedSegment]
        var segment: Int
        var index: Int
        var cycle: Bool
        var eventsPending: Bool
        var backlog: [SavedEvent]
    }

    struct SavedInterrupter: Codable, Equatable, Sendable {
        var management: UInt32
        var moderation: UInt32
        var tableSize: UInt32
        var tableBase: UInt64
        var dequeue: UInt64
        var ring: SavedEventRing
    }

    // Times by the guest's counter go on from the saved counter as they are.
    struct SavedState: Codable, Equatable, Sendable {
        var function: PCIFunction.SavedState
        var command: UInt32
        var status: UInt32
        var notification: UInt32
        var commandRing: SavedRing
        var commandRingRunning: Bool
        var contexts: UInt64
        var configuration: UInt32
        var ports: [UInt32]
        var slots: [SavedSlot]
        var interrupter: SavedInterrupter
        var restorable: SavedEventRing?
        var started: Duration?
        var lastWrap: Int64
        var suspendedAt: [Duration?]
        var owners: [Int?]
        var devices: [DeviceState?]
    }

    func capture() throws -> DeviceState {
        let function = capturedFunction()
        let (saved, devices) = registers.withLock { () -> (SavedState, [(any USBDevice)?]) in
            let interrupter = state.interrupter
            let saved = SavedState(
                function: function, command: state.command, status: state.status, notification: state.notification,
                commandRing: SavedRing(dequeue: state.commandRing.dequeue, cycle: state.commandRing.cycle),
                commandRingRunning: state.commandRingRunning, contexts: state.contexts,
                configuration: state.configuration, ports: state.ports,
                slots: state.slots.sorted { $0.key < $1.key }.map { id, slot in
                    SavedSlot(
                        id: id, port: slot.port, context: slot.context,
                        endpoints: slot.endpoints.sorted { $0.key < $1.key }.map { number, endpoint in
                            SavedEndpoint(
                                number: number, state: endpoint.state.rawValue,
                                ring: SavedRing(dequeue: endpoint.ring.dequeue, cycle: endpoint.ring.cycle),
                                progress: endpoint.progress, isWaiting: endpoint.isWaiting,
                                interval: endpoint.interval, due: endpoint.due, type: endpoint.type,
                                maxPayload: endpoint.maxPayload,
                                isochronous: endpoint.isochronous.map {
                                    SavedIsochronous(
                                        interval: $0.interval, judged: $0.judged.map(\.placement), last: $0.last)
                                })
                        })
                },
                interrupter: SavedInterrupter(
                    management: interrupter.management, moderation: interrupter.moderation,
                    tableSize: interrupter.tableSize, tableBase: interrupter.tableBase, dequeue: interrupter.dequeue,
                    ring: Self.saved(interrupter.ring)),
                restorable: state.restorable.map(Self.saved), started: state.started, lastWrap: state.lastWrap,
                suspendedAt: state.suspendedAt,
                owners: state.owners, devices: [])
            return (saved, devices)
        }
        var withDevices = saved
        withDevices.devices = try devices.map { try $0?.capture() }
        return .xhci(withDevices)
    }

    // As the guest's commands could have left it, each value checked as a command checks it. The controller stays
    // quiesced until `resume`, which looks at every port as a device's wake does.
    func restore(_ saved: DeviceState) throws {
        guard case .xhci(let saved) = saved else { throw DeviceState.mismatch("the USB controller", saved) }
        // A switched port has its device as the save had it; the machine then follows its setting.
        let devices = registers.withLock { () -> [(any USBDevice)?] in
            guard saved.devices.count == Self.portCount else { return self.devices }
            for (port, device) in switchedDevices {
                let isSaved = saved.devices[port - 1] != nil
                self.devices[port - 1] = isSaved ? device : nil
                if isSaved {
                    device.connect { [weak self] in self?.wake(port: port) }
                }
            }
            return self.devices
        }
        let name = "the USB controller"
        func check(_ condition: Bool, _ problem: String) throws {
            if !condition { throw DeviceState.invalid(name, problem) }
        }
        try check(
            saved.ports.count == Self.portCount && saved.suspendedAt.count == Self.portCount
                && saved.owners.count == Self.portCount && saved.devices.count == Self.portCount,
            "has another number of ports")
        try check(
            zip(saved.devices, devices).allSatisfy { ($0 == nil) == ($1 == nil) }, "had devices on other ports")
        let saving = saved.interrupter
        var interrupter = Interrupter()
        interrupter.management = saving.management
        interrupter.moderation = saving.moderation
        interrupter.tableSize = saving.tableSize
        interrupter.tableBase = saving.tableBase
        interrupter.dequeue = saving.dequeue
        interrupter.ring = try eventRing(saving.ring, check: check)
        let restorable = try saved.restorable.map { try eventRing($0, check: check) }
        // A slot whose device was unplugged stays until software disables it, and owns nothing.
        func emptied(_ port: Int) -> Bool {
            Self.comesAndGoes(port) && devices[port - 1] == nil
        }
        var slots: [Int: Slot] = [:]
        for slot in saved.slots {
            try check(
                (1...Self.slotCount).contains(slot.id) && slots[slot.id] == nil
                    && (slot.port == 0 && slot.context == 0 && slot.endpoints.isEmpty
                        || (1...Self.portCount).contains(slot.port)
                            && (devices[slot.port - 1] != nil || emptied(slot.port)))
                    && (slot.context == 0 || memory.host(slot.context, count: 0x20 * 32) != nil),
                "has slot \(slot.id) of a shape it cannot have")
            var endpoints: [Int: Endpoint] = [:]
            for endpoint in slot.endpoints {
                guard (1...31).contains(endpoint.number), endpoints[endpoint.number] == nil, endpoint.progress >= 0,
                    let state = EndpointState(rawValue: endpoint.state), state != .disabled,
                    endpoint.type <= 7, (0...Self.payloadLimit).contains(endpoint.maxPayload)
                else { throw DeviceState.invalid(name, "has an endpoint of slot \(slot.id) it cannot have") }
                let ring = Ring(dequeue: endpoint.ring.dequeue, cycle: endpoint.ring.cycle)
                var restored = Endpoint(
                    state: state, ring: ring, progress: endpoint.progress, isWaiting: endpoint.isWaiting,
                    interval: endpoint.interval, due: endpoint.due, type: endpoint.type, maxPayload: endpoint.maxPayload
                )
                if let saving = endpoint.isochronous {
                    guard Self.isIsochronous(endpoint.type), (1...(1 << 15)).contains(saving.interval),
                        saving.judged.count <= IsochronousSchedule.judgedLimit,
                        let isochronous = rejudged(saving, from: ring)
                    else { throw DeviceState.invalid(name, "has an isochronous endpoint it cannot have") }
                    restored.isochronous = isochronous
                }
                endpoints[endpoint.number] = restored
            }
            slots[slot.id] = Slot(port: slot.port, context: slot.context, endpoints: endpoints)
        }
        for (index, owner) in saved.owners.enumerated() {
            try check(owner.map { slots[$0]?.port == index + 1 } ?? true, "has port \(index + 1) on a slot not its own")
            try check(owner == nil || !emptied(index + 1), "has empty port \(index + 1) on a slot")
        }
        try restoreFunction(saved.function)
        for (device, state) in zip(devices, saved.devices) {
            if let device, let state {
                try device.restore(state)
            }
        }
        registers.withLock {
            var restored = State(ports: saved.ports)
            restored.command = saved.command
            restored.status = saved.status
            restored.notification = saved.notification
            restored.commandRing = Ring(dequeue: saved.commandRing.dequeue, cycle: saved.commandRing.cycle)
            restored.commandRingRunning = saved.commandRingRunning
            restored.contexts = saved.contexts
            restored.configuration = saved.configuration
            restored.slots = slots
            restored.interrupter = interrupter
            restored.restorable = restorable
            restored.started = saved.started
            restored.lastWrap = saved.lastWrap
            restored.suspendedAt = saved.suspendedAt
            restored.owners = saved.owners
            state = restored
            for (index, since) in saved.suspendedAt.enumerated() where since != nil {
                guard let device = devices[index] else { continue }
                device.setSuspended(true)
                let wakeup = device.isRemoteWakeupEnabled ? "on" : "off"
                logLink("xHCI port \(index + 1) restored in U3, remote wakeup \(wakeup)")
            }
            isQuiesced = true
            deferredWakes = Set(1...Self.portCount)
        }
    }

    private static func saved(_ ring: EventRing) -> SavedEventRing {
        SavedEventRing(
            segments: ring.segments.map { SavedSegment(base: $0.base, size: $0.size) }, segment: ring.segment,
            index: ring.index, cycle: ring.cycle, eventsPending: ring.eventsPending,
            backlog: ring.backlog.map {
                SavedEvent(
                    parameter: $0.0.parameter, status: $0.0.status, control: $0.0.control, interrupt: $0.interrupt)
            })
    }

    // Checked as ERSTBA's write would have left it.
    private func eventRing(_ saved: SavedEventRing, check: (Bool, String) throws -> Void) throws -> EventRing {
        try check(
            saved.segments.count <= 1 << Self.segmentTableMax && saved.backlog.count <= Self.backlogLimit
                && saved.segments.allSatisfy { (16...4096).contains($0.size) }
                && (saved.segments.isEmpty
                    ? saved.segment == 0 && saved.index == 0
                    : saved.segments.indices.contains(saved.segment)
                        && (0..<saved.segments[saved.segment].size).contains(saved.index)),
            "has an event ring it cannot have")
        var ring = EventRing()
        for segment in saved.segments {
            try check(memory.host(segment.base, count: segment.size * 16) != nil, "has an event ring outside memory")
            ring.segments.append((segment.base, segment.size))
        }
        ring.segment = saved.segment
        ring.index = saved.index
        ring.cycle = saved.cycle
        ring.eventsPending = saved.eventsPending
        ring.backlog = saved.backlog.map {
            (TRB(parameter: $0.parameter, status: $0.status, control: $0.control), $0.interrupt)
        }
        return ring
    }

    // The saved placements against the TDs that the restored memory holds from the dequeue pointer on.
    private func rejudged(_ saved: SavedIsochronous, from ring: Ring) -> Isochronous? {
        var isochronous = Isochronous(interval: saved.interval, fetched: ring)
        isochronous.last = saved.last
        for placement in saved.judged {
            // Each TD was found within one doorbell's or wake's fetch when it was judged.
            var budget = Self.trbLimit
            guard
                let td = fetchTD(
                    isochronous.fetched, control: false, budget: &budget, limit: IsochronousSchedule.trbsPerTD)
            else { return nil }
            isochronous.judged.append(JudgedTD(placement: placement, trbs: td.trbs, next: td.next))
            isochronous.fetched = td.next
        }
        return isochronous
    }

    // Events that wait for room on the event ring: a driver that reads none still gets its ports' changes, up to the
    // limit, past which the next are lost.
    private static let backlogLimit = 4096

    // With `registers` held: what a device's wake does.
    private func serveWake(_ port: Int) {
        guard devices.indices.contains(port - 1), devices[port - 1] != nil else { return }
        if state.ports[port - 1] >> 5 & 0xF == LinkState.u3 {
            signalWakeup(port)
        } else if state.running {
            serve(port: port)
        }
    }

    // MARK: - State

    private struct Ring {
        var dequeue: UInt64 = 0
        var cycle = false
    }

    private enum EndpointState: UInt32 {
        case disabled = 0
        case running, halted, stopped, error
    }

    private struct Endpoint {
        var state: EndpointState
        var ring: Ring
        // Bytes of the TD at the dequeue pointer that have moved, when its device stopped part way.
        var progress = 0
        // The TD at the dequeue pointer went to its device, which had nothing for it yet.
        var isWaiting = false
        // An interrupt endpoint's service interval, and the guest's counter from which it may move its next TD.
        var interval: Duration?
        var due: Duration?
        // The context's EP Type and Max ESIT Payload (6.2.3).
        var type: UInt32 = 0
        var maxPayload = 0
        var isochronous: Isochronous?
    }

    // An isochronous endpoint's TDs judged and not yet done, in ring order, and where the next is fetched (ADR-0099).
    private struct Isochronous {
        // The context's, in microframes.
        var interval: Int
        var judged: [JudgedTD] = []
        var fetched: Ring
        // The last judged TD's target; nil at a stream's start and after its ring ran empty.
        var last: Int64?

        // Software stopped the endpoint or moved its dequeue pointer: the next TD starts a stream.
        mutating func restart(at ring: Ring) {
            judged = []
            fetched = ring
            last = nil
        }
    }

    private struct JudgedTD {
        var placement: IsochronousSchedule.Placement
        var trbs: [(UInt64, TRB)]
        var next: Ring
    }

    // Work that waits for the guest's counter.
    private enum Check: Hashable {
        case wakeup(port: Int)
        case service(slot: Int, endpoint: Int)
        // The next MFINDEX Wrap Event (4.14.2).
        case wrap
    }

    private struct Slot {
        var port = 0
        var context: UInt64 = 0
        var endpoints: [Int: Endpoint] = [:]
    }

    // The event ring's state machine (4.9.4), which ERSTBA's write starts over and Restore State puts back.
    private struct EventRing {
        var segments: [(base: UInt64, size: Int)] = []
        var segment = 0
        var index = 0
        var cycle = true
        // IPE (4.17.5).
        var eventsPending = false
        var backlog: [(TRB, interrupt: Bool)] = []

        var enqueue: UInt64 { segments[segment].base + UInt64(index * 16) }

        var next: (segment: Int, index: Int) {
            index + 1 < segments[segment].size ? (segment, index + 1) : ((segment + 1) % segments.count, 0)
        }

        func hasSameSegments(as other: EventRing) -> Bool {
            segments.elementsEqual(other.segments) { $0 == $1 }
        }
    }

    private struct Interrupter {
        var management: UInt32 = 0
        var moderation: UInt32 = 0x0FA0
        var tableSize: UInt32 = 0
        var tableBase: UInt64 = 0
        var dequeue: UInt64 = 0
        var ring = EventRing()

        var isFull: Bool {
            guard !ring.segments.isEmpty else { return false }
            let next = ring.next
            return ring.segments[next.segment].base + UInt64(next.index * 16) == dequeue & ~0xF
        }

        var isEmpty: Bool {
            ring.segments.isEmpty || ring.enqueue == dequeue & ~0xF
        }
    }

    private struct State {
        var command: UInt32 = 0
        var status: UInt32 = Status.halted
        var notification: UInt32 = 0
        var commandRing = Ring()
        var commandRingRunning = false
        var contexts: UInt64 = 0
        var configuration: UInt32 = 0
        var ports: [UInt32]
        var slots: [Int: Slot] = [:]
        var interrupter = Interrupter()
        // What the last Save State kept, until the controller runs again (4.23.2).
        var restorable: EventRing?
        // The guest's counter at Run/Stop, from which MFINDEX counts, and the last wrap posted.
        var started: Duration?
        var lastWrap: Int64 = 0
        // When the guest put each port in U3, by its counter, while the port's device is suspended.
        var suspendedAt: [Duration?] = Array(repeating: nil, count: XHCIController.portCount)
        // The slot that last addressed each port's device, the only one it answers.
        var owners: [Int?] = Array(repeating: nil, count: XHCIController.portCount)
        // Isochronous service waited for room on the event ring.
        var isochronousHeld = false

        var running: Bool { command & 1 != 0 }
        var wrapsEnabled: Bool { command & 1 << 10 != 0 }
    }

    private struct LinkLines {
        var minute: Duration?
        var written = 0
        var leftOut = 0
        var firstLeftOut = Date.distantPast
    }

    private enum Status {
        static let halted: UInt32 = 1 << 0
        static let eventInterrupt: UInt32 = 1 << 3
        static let portChange: UInt32 = 1 << 4
        static let saveRestoreError: UInt32 = 1 << 10
        static let writeOneToClear: UInt32 = 1 << 2 | 1 << 3 | 1 << 4 | 1 << 10
    }

    private enum PortStatus {
        static let connected: UInt32 = 1 << 0
        static let enabled: UInt32 = 1 << 1
        static let reset: UInt32 = 1 << 4
        static let linkState: UInt32 = 0xF << 5
        static let power: UInt32 = 1 << 9
        static let linkWriteStrobe: UInt32 = 1 << 16
        static let connectChange: UInt32 = 1 << 17
        static let warmResetChange: UInt32 = 1 << 19
        static let resetChange: UInt32 = 1 << 21
        static let linkChange: UInt32 = 1 << 22
        static let changes: UInt32 = 0x7F << 17
        static let wakeOnConnect: UInt32 = 1 << 25
        static let wakeOnDisconnect: UInt32 = 1 << 26
        static let wakeEnables: UInt32 = 0b111 << 25
        static let warmReset: UInt32 = 1 << 31
    }

    private enum LinkState {
        static let u0: UInt32 = 0
        static let u3: UInt32 = 3
        static let rxDetect: UInt32 = 5
        static let polling: UInt32 = 7
        static let resume: UInt32 = 15
    }

    // Completion codes (6.4.5).
    fileprivate enum Completion: UInt32 {
        case success = 1
        case babbleDetected = 3
        case transactionError = 4
        case trbError = 5
        case stall = 6
        case noSlots = 9
        case slotNotEnabled = 11
        case endpointNotEnabled = 12
        case shortPacket = 13
        case ringUnderrun = 14
        case ringOverrun = 15
        case parameterError = 17
        case contextStateError = 19
        case isochBufferOverrun = 22
        case missedService = 23
        case commandRingStopped = 24
        case stopped = 26
        case stoppedLengthInvalid = 27
    }

    // HCRST (4.2): every register returns to its default and every port reports what is plugged into it.
    private func resetController() {
        for port in 1...Self.portCount {
            endSuspension(port)
        }
        let ports = (0..<Self.portCount).map { index -> UInt32 in
            guard let device = devices[index] else {
                return PortStatus.power | LinkState.rxDetect << 5
            }
            device.reset()
            return Self.connected(port: index + 1, speed: device.speed) | PortStatus.connectChange
        }
        state = State(ports: ports)
    }

    // A port with a device just plugged in: a USB 2.0 port waits for software's reset (4.19.1.1), a USB 3.0 port
    // trains its link and is enabled in U0 at once (4.19.1.2).
    private static func connected(port: Int, speed: UInt32) -> UInt32 {
        let status = PortStatus.connected | PortStatus.power | speed << 10
        guard superSpeedPorts.contains(port) else { return status | LinkState.polling << 5 }
        return status | PortStatus.enabled | LinkState.u0 << 5
    }

    // MARK: - Registers

    override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 {
        if let value = readMessageTable(index, at: offset, width: width) { return value }
        return registers.withLock {
            let aligned = offset & ~3
            if width == 8 {
                return read32(aligned) | read32(aligned + 4) << 32
            }
            let value = read32(aligned) >> ((offset & 3) * 8)
            return width == 4 ? value : value & ((1 << (width * 8)) - 1)
        }
    }

    override func writeBAR(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) {
        if writeMessageTable(index, value, at: offset, width: width) { return }
        // Software writes registers as Dwords (5.1), and 64-bit registers as two of them or as one Qword.
        guard offset & 3 == 0, width >= 4 else { return }
        registers.withLock {
            // A Qword write of CRCR acts at once: its stop or abort must not let its upper half move the pointer.
            if width == 8, offset == Self.operational + 0x18 {
                writeCommandRing(value)
            } else {
                write32(UInt32(truncatingIfNeeded: value), at: offset)
                if width == 8 {
                    write32(UInt32(truncatingIfNeeded: value >> 32), at: offset + 4)
                }
            }
            updateInterrupt()
        }
    }

    private func read32(_ offset: UInt64) -> UInt64 {
        let value: UInt32
        switch offset {
        // CAPLENGTH and HCIVERSION 1.0.
        case 0x00: value = 0x0100_0000 | UInt32(Self.operational)
        // HCSPARAMS1: device slots, one interrupter, ports.
        case 0x04: value = UInt32(Self.slotCount) | 1 << 8 | UInt32(Self.portCount) << 24
        // HCSPARAMS2: up to 2^ERST Max event ring segments; IST in frames, two (4.14.2.1.4).
        case 0x08: value = UInt32(Self.segmentTableMax) << 4 | 1 << 3 | UInt32(IsochronousSchedule.threshold / 8)
        case 0x0C: value = 0
        // HCCPARAMS1: 64-bit addresses, no secondary stream IDs, extended capabilities from 0x20.
        case 0x10: value = 1 | 1 << 7 | UInt32(0x20 >> 2) << 16
        case 0x14: value = UInt32(Self.doorbells)
        case 0x18: value = UInt32(Self.runtime)
        case 0x1C: value = 0
        // Supported Protocol capabilities (7.2) with the default speed IDs: USB 2.0 up to the first USB 3.0 port, then,
        // 0x10 bytes on, USB 3.0 on the rest.
        case 0x20: value = 0x0200_0402
        case 0x24: value = 0x2042_5355
        case 0x28: value = UInt32(Self.superSpeedPorts.lowerBound - 1) << 8 | 1
        case 0x2C: value = 0
        case 0x30: value = 0x0300_0002
        case 0x34: value = 0x2042_5355
        case 0x38: value = UInt32(Self.superSpeedPorts.count) << 8 | UInt32(Self.superSpeedPorts.lowerBound)
        case 0x3C: value = 0
        case Self.operational + 0x00: value = state.command
        case Self.operational + 0x04: value = state.status
        // 4 KiB pages.
        case Self.operational + 0x08: value = 1
        case Self.operational + 0x14: value = state.notification
        // CRCR reads as zero but for Command Ring Running.
        case Self.operational + 0x18: value = state.commandRingRunning ? 1 << 3 : 0
        case Self.operational + 0x1C: value = 0
        case Self.operational + 0x30: value = UInt32(truncatingIfNeeded: state.contexts)
        case Self.operational + 0x34: value = UInt32(truncatingIfNeeded: state.contexts >> 32)
        case Self.operational + 0x38: value = state.configuration
        case Self.ports..<Self.ports + UInt64(Self.portCount) * 0x10:
            value = (offset - Self.ports) % 0x10 == 0 ? state.ports[Int(offset - Self.ports) / 0x10] : 0
        case Self.runtime: value = microframeIndex
        case Self.runtime + 0x20: value = state.interrupter.management
        case Self.runtime + 0x24: value = state.interrupter.moderation
        case Self.runtime + 0x28: value = state.interrupter.tableSize
        case Self.runtime + 0x30: value = UInt32(truncatingIfNeeded: state.interrupter.tableBase)
        case Self.runtime + 0x34: value = UInt32(truncatingIfNeeded: state.interrupter.tableBase >> 32)
        case Self.runtime + 0x38: value = UInt32(truncatingIfNeeded: state.interrupter.dequeue)
        case Self.runtime + 0x3C: value = UInt32(truncatingIfNeeded: state.interrupter.dequeue >> 32)
        default: value = 0
        }
        return UInt64(value)
    }

    private func write32(_ value: UInt32, at offset: UInt64) {
        switch offset {
        case Self.operational + 0x00: writeCommand(value)
        case Self.operational + 0x04: state.status &= ~(value & Status.writeOneToClear)
        case Self.operational + 0x14: state.notification = value & 0xFFFF
        case Self.operational + 0x18:
            writeCommandRing(state.commandRing.dequeue & ~0xFFFF_FFFF | UInt64(value))
        case Self.operational + 0x1C:
            if !state.commandRingRunning {
                state.commandRing.dequeue = state.commandRing.dequeue & 0xFFFF_FFFF | UInt64(value) << 32
            }
        case Self.operational + 0x30: state.contexts = state.contexts & ~0xFFFF_FFFF | UInt64(value & ~0x3F)
        case Self.operational + 0x34: state.contexts = state.contexts & 0xFFFF_FFFF | UInt64(value) << 32
        case Self.operational + 0x38: state.configuration = value & 0x3FF
        case Self.ports..<Self.ports + UInt64(Self.portCount) * 0x10:
            if (offset - Self.ports) % 0x10 == 0 {
                writePort(Int(offset - Self.ports) / 0x10 + 1, value)
            }
        case Self.runtime + 0x20:
            // IP is write-1-to-clear, IE read-write.
            let pending = state.interrupter.management & 1 & ~value
            state.interrupter.management = pending | value & 0b10
        case Self.runtime + 0x24: state.interrupter.moderation = value
        case Self.runtime + 0x28: state.interrupter.tableSize = value & 0xFFFF
        case Self.runtime + 0x30:
            state.interrupter.tableBase = state.interrupter.tableBase & ~0xFFFF_FFFF | UInt64(value & ~0x3F)
            resetEventRing()
        case Self.runtime + 0x34:
            state.interrupter.tableBase = state.interrupter.tableBase & 0xFFFF_FFFF | UInt64(value) << 32
            resetEventRing()
        case Self.runtime + 0x38: writeEventDequeue(low: value)
        case Self.runtime + 0x3C:
            state.interrupter.dequeue = state.interrupter.dequeue & 0xFFFF_FFFF | UInt64(value) << 32
            flushEvents()
        case Self.doorbells...Self.doorbells + UInt64(Self.slotCount) * 4:
            ring(doorbell: Int(offset - Self.doorbells) / 4, target: Int(value & 0xFF))
        default:
            break
        }
    }

    private func writeCommand(_ value: UInt32) {
        if value & 0b10 != 0 {
            resetController()
            return
        }
        let wasRunning = state.running
        let wrapped = state.wrapsEnabled
        // Run/Stop, Interrupter Enable, Host System Error Enable and Enable Wrap Event.
        state.command = value & (1 | 1 << 2 | 1 << 3 | 1 << 10)
        // CSS and CRS act on a controller halted before and after the write, and complete at once (5.4.1).
        if !wasRunning, !state.running {
            if value & 1 << 8 != 0 { saveState() }
            if value & 1 << 9 != 0 { restoreState() }
        }
        if state.running, !wasRunning {
            state.restorable = nil
            state.status &= ~Status.halted
            state.started = guestClock()
            state.lastWrap = 0
            armWrap()
            // Change bits set while halted, such as CSC after a reset, post their events now (4.19.2, 4.19.4).
            for number in 1...Self.portCount where state.ports[number - 1] & PortStatus.changes != 0 {
                post(.event(.portStatusChange, parameter: UInt64(number) << 24, code: .success))
            }
        } else if !state.running, wasRunning {
            state.status |= Status.halted
            state.commandRingRunning = false
            state.started = nil
        } else if state.running, state.wrapsEnabled, !wrapped {
            state.lastWrap = IsochronousSchedule.lastWrap(atOrBefore: microframe(now: guestClock()))
            armWrap()
        }
    }

    // Slots and endpoints keep their state until HCRST, so Save State keeps only the event ring (4.23.2).
    private func saveState() {
        state.status &= ~Status.saveRestoreError
        state.restorable = state.interrupter.ring
    }

    // SRE without a save, after the controller ran, after HCRST or over another segment table (4.23.2.1).
    private func restoreState() {
        state.status &= ~Status.saveRestoreError
        guard let saved = state.restorable, saved.hasSameSegments(as: state.interrupter.ring) else {
            state.status |= Status.saveRestoreError
            return
        }
        state.interrupter.ring = saved
    }

    // While the ring runs, only Command Stop and Command Abort count (5.4.5).
    private func writeCommandRing(_ value: UInt64) {
        if state.commandRingRunning {
            // Commands complete as they are rung, so none is in progress to abort (4.6.1.2).
            if value & 0b110 != 0 {
                state.commandRingRunning = false
                post(.event(.commandCompletion, parameter: state.commandRing.dequeue, code: .commandRingStopped))
            }
            return
        }
        state.commandRing.dequeue = value & ~0x3F
        state.commandRing.cycle = value & 1 != 0
    }

    // MFINDEX counts the guest's counter, which stands still while the machine holds the guest and over the Mac's sleep
    // (ADR-0099).
    private var microframeIndex: UInt32 {
        UInt32(truncatingIfNeeded: microframe(now: guestClock())) & 0x3FFF
    }

    // Microframes since Run/Stop, never wrapping.
    private func microframe(now: Duration) -> Int64 {
        guard let started = state.started else { return 0 }
        return Self.microframes(in: now - started)
    }

    static func microframes(in duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 8000 + attoseconds / 125_000_000_000_000
    }

    private func guestTime(ofMicroframe microframe: Int64) -> Duration? {
        state.started.map { $0 + .microseconds(microframe * 125) }
    }

    // MARK: - Ports

    private func writePort(_ number: Int, _ value: UInt32) {
        var status = state.ports[number - 1]
        status &= ~(value & PortStatus.changes)
        // Writing 1 to Port Enabled disables the port.
        if value & PortStatus.enabled != 0 {
            status &= ~PortStatus.enabled
        }
        status = status & ~PortStatus.wakeEnables | value & PortStatus.wakeEnables
        var notify: UInt32 = 0
        var suspends = false
        var resumes = false
        if value & PortStatus.linkWriteStrobe != 0 {
            let current = status >> 5 & 0xF
            let requested = value >> 5 & 0xF
            switch requested {
            case LinkState.u0 where current == LinkState.u3 || current == LinkState.resume:
                status = status & ~PortStatus.linkState | LinkState.u0 << 5
                notify |= PortStatus.linkChange
                resumes = true
            // Software suspends only an enabled port (4.15.1).
            case LinkState.u3 where current < LinkState.u3:
                status = status & ~PortStatus.linkState | LinkState.u3 << 5
                suspends = status & PortStatus.enabled != 0
            case LinkState.resume where current == LinkState.u3:
                status = status & ~PortStatus.linkState | LinkState.resume << 5
            default:
                break
            }
        }
        if status & PortStatus.enabled == 0 {
            endSuspension(number)
        }
        // A port reset finishes at once: the port is enabled, in U0 (4.19.5). A USB 3.0 port also takes a warm reset,
        // which sets its own change bit too.
        let warm = value & PortStatus.warmReset != 0 && Self.superSpeedPorts.contains(number)
        if value & PortStatus.reset != 0 || warm, status & PortStatus.connected != 0 {
            endSuspension(number)
            devices[number - 1]?.reset()
            status = status & ~PortStatus.linkState | PortStatus.enabled | LinkState.u0 << 5
            notify |= PortStatus.resetChange | (warm ? PortStatus.warmResetChange : 0)
            suspends = false
            resumes = false
        }
        state.ports[number - 1] = status
        if suspends {
            suspend(number)
        } else if resumes, let since = endSuspension(number) {
            logLink("xHCI port \(number) back in U0 after \(Self.milliseconds(guestClock() - since)) ms in U3")
        }
        if notify != 0 {
            notifyPort(number, notify)
        }
        // A real controller's schedule goes on for the endpoints software did not stop.
        if resumes, state.running {
            serve(port: number)
        }
    }

    private func suspend(_ number: Int) {
        guard let device = devices[number - 1] else { return }
        device.setSuspended(true)
        state.suspendedAt[number - 1] = guestClock()
        logLink("xHCI port \(number) suspended, remote wakeup \(device.isRemoteWakeupEnabled ? "on" : "off")")
        // Input that came before the suspend wakes the port once the bus has been idle long enough.
        signalWakeup(number)
    }

    @discardableResult
    private func endSuspension(_ number: Int) -> Duration? {
        guard let since = state.suspendedAt[number - 1] else { return nil }
        state.suspendedAt[number - 1] = nil
        devices[number - 1]?.setSuspended(false)
        return since
    }

    // Remote wakeup (4.15.2.1): a suspended device with input and DEVICE_REMOTE_WAKEUP set signals resume once the bus
    // has been idle 5 ms by the guest's counter, and its port goes to Resume. Wake enables do not gate it (4.15.2.3).
    private func signalWakeup(_ number: Int) {
        let status = state.ports[number - 1]
        guard status & PortStatus.enabled != 0, status >> 5 & 0xF == LinkState.u3,
            let since = state.suspendedAt[number - 1]
        else { return }
        guard let device = devices[number - 1], device.isRemoteWakeupEnabled, device.hasInput else { return }
        let idle = guestClock() - since
        guard idle >= Self.wakeDelay else {
            schedule(.wakeup(port: number), in: Self.wakeDelay - idle)
            return
        }
        state.ports[number - 1] = status & ~PortStatus.linkState | LinkState.resume << 5
        logLink("xHCI port \(number) resumed by its device after \(Self.milliseconds(idle)) ms in U3")
        notifyPort(number, PortStatus.linkChange)
        wakeTheSystem(for: number)
    }

    // A halted controller or one in D3hot posts no event, so only a PME tells the guest (ADR-0178).
    private func wakeTheSystem(for number: Int) {
        guard powerManagement != nil, !state.running || powerState != .d0 else { return }
        if signalPowerEvent() {
            logLink("xHCI port \(number) woke the guest with a PME")
        } else if !powerEventEnabled {
            logLink("xHCI port \(number) resumed with the controller halted and PME off")
        }
    }

    private func schedule(_ check: Check, in delay: Duration) {
        guard checks.insert(check).inserted else { return }
        let asked = guestClock()
        after(delay) { [weak self] in self?.run(check, asked: asked) }
    }

    private func run(_ check: Check, asked: Duration) {
        registers.withLock {
            guard !stopped else { return }
            checks.remove(check)
            guard !isQuiesced else {
                deferredChecks.insert(check)
                return
            }
            // The machine holds the guest.
            guard guestClock() != asked else {
                schedule(check, in: Self.heldRecheck)
                return
            }
            perform(check)
            updateInterrupt()
        }
    }

    // With `registers` held.
    private func perform(_ check: Check) {
        switch check {
        case .wakeup(let port):
            signalWakeup(port)
        case .service(let slot, let endpoint):
            var budget = Self.trbLimit
            if state.running, transfer(slot: slot, endpoint: endpoint, budget: &budget) {
                serve(slot: slot, budget: &budget)
            }
        case .wrap:
            postWrap()
        }
    }

    // With Run/Stop and EWE, a wrap event at each wrap of MFINDEX, by the guest's counter (4.14.2): the check comes
    // back until the counter got there.
    private func armWrap() {
        guard state.running, state.wrapsEnabled, let started = state.started else { return }
        let next = IsochronousSchedule.nextWrap(after: state.lastWrap)
        schedule(.wrap, in: max(.zero, started + .microseconds(next * 125) - guestClock()))
    }

    private func postWrap() {
        guard state.running, state.wrapsEnabled else { return }
        let wrap = IsochronousSchedule.lastWrap(atOrBefore: microframe(now: guestClock()))
        // While events wait for room the wrap passes unposted, as isochronous TDs are not served, and the check comes
        // back at the next one.
        if wrap > state.lastWrap {
            state.lastWrap = wrap
            if !eventsBackUp {
                post(.event(.mfindexWrap, parameter: 0, code: .success))
            }
        }
        armWrap()
    }

    private var eventsBackUp: Bool {
        !state.interrupter.ring.backlog.isEmpty || state.interrupter.isFull
    }

    // A Port Status Change Event when a change bit goes from 0 to 1, only while the controller runs (4.19.2); PCD
    // follows the change bits either way (5.4.2).
    private func notifyPort(_ number: Int, _ changes: UInt32) {
        guard state.ports[number - 1] & changes != changes else { return }
        state.ports[number - 1] |= changes
        state.status |= Status.portChange
        guard state.running else { return }
        post(.event(.portStatusChange, parameter: UInt64(number) << 24, code: .success))
    }

    // At most `linesPerMinute` a minute of the guest's counter; the next line after says how many were left out.
    private func logLink(_ line: String) {
        let now = guestClock()
        if let minute = linkLines.minute, now - minute < .seconds(60) {
            guard linkLines.written < Self.linesPerMinute else {
                if linkLines.leftOut == 0 { linkLines.firstLeftOut = .now }
                linkLines.leftOut += 1
                return
            }
        } else {
            linkLines.minute = now
            linkLines.written = 0
        }
        linkLines.written += 1
        guard linkLines.leftOut > 0 else {
            notice(line)
            return
        }
        let since = linkLines.firstLeftOut.formatted(
            Date.ISO8601FormatStyle(timeZone: .current).time(includingFractionalSeconds: false))
        notice("\(line) (\(linkLines.leftOut) more since \(since))")
        linkLines.leftOut = 0
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
    }

    // MARK: - Event ring

    // ERSTBA's write: PCS 1 at the first segment, IPE clear (4.9.4, 4.17.5).
    private func resetEventRing() {
        var ring = EventRing()
        let count = min(Int(state.interrupter.tableSize), 1 << Self.segmentTableMax)
        for entry in 0..<count {
            let address = state.interrupter.tableBase + UInt64(entry * 16)
            // A segment outside RAM is refused as one of a bad size is, so every event's address is in RAM.
            guard let base = memory.load(UInt64.self, at: address),
                let size = memory.load(UInt32.self, at: address + 8),
                (16...4096).contains(Int(size & 0xFFFF)),
                memory.host(base & ~0x3F, count: Int(size & 0xFFFF) * 16) != nil
            else {
                ring.segments = []
                break
            }
            ring.segments.append((base & ~0x3F, Int(size & 0xFFFF)))
        }
        state.interrupter.ring = ring
    }

    private func writeEventDequeue(low value: UInt32) {
        var dequeue = state.interrupter.dequeue & ~0xFFFF_FFFF | UInt64(value & ~0b1000)
        // Event Handler Busy is write-1-to-clear.
        if value & 0b1000 == 0 {
            dequeue |= state.interrupter.dequeue & 0b1000
        }
        state.interrupter.dequeue = dequeue
        flushEvents()
    }

    // An empty ring clears IPE; otherwise IPE sets IP again once EHB is clear (4.17.2, 4.17.5).
    private func flushEvents() {
        while !state.interrupter.ring.backlog.isEmpty, !state.interrupter.isFull {
            let (event, interrupt) = state.interrupter.ring.backlog.removeFirst()
            write(event, interrupt: interrupt)
        }
        if state.isochronousHeld, !eventsBackUp {
            scheduler?.wake()
        }
        if state.interrupter.isEmpty {
            state.interrupter.ring.eventsPending = false
        } else if state.interrupter.ring.eventsPending, state.interrupter.dequeue & 0b1000 == 0 {
            raisePending()
        }
    }

    private func post(_ event: TRB, interrupt: Bool = true) {
        guard !state.interrupter.ring.segments.isEmpty else { return }
        if !state.interrupter.ring.backlog.isEmpty || state.interrupter.isFull {
            if state.interrupter.ring.backlog.count < Self.backlogLimit {
                state.interrupter.ring.backlog.append((event, interrupt))
            }
            return
        }
        write(event, interrupt: interrupt)
    }

    private func write(_ event: TRB, interrupt: Bool) {
        var ring = state.interrupter.ring
        memory.write(event, at: ring.enqueue, cycle: ring.cycle)
        let next = ring.next
        if next.segment == 0, next.index == 0 {
            ring.cycle.toggle()
        }
        (ring.segment, ring.index) = next
        if interrupt {
            ring.eventsPending = true
        }
        state.interrupter.ring = ring
        if interrupt {
            raisePending()
        }
    }

    // IP becomes set unless the handler is still busy with earlier events (EHB, 4.17.2).
    private func raisePending() {
        guard state.interrupter.dequeue & 0b1000 == 0 else { return }
        if state.interrupter.management & 1 == 0 {
            state.status |= Status.eventInterrupt
        }
        state.interrupter.management |= 1
        state.interrupter.dequeue |= 0b1000
    }

    // The pin follows IP. A message goes out when IP becomes set, and clears it (5.5.2.1).
    private func updateInterrupt() {
        let enabled = state.interrupter.management & 0b10 != 0 && state.command & 0b100 != 0
        if enabled, state.interrupter.management & 1 != 0, signal(vector: 0) {
            state.interrupter.management &= ~1
        }
        raiseInterrupt(enabled && state.interrupter.management & 1 != 0)
    }

    // MARK: - Doorbells

    private func ring(doorbell: Int, target: Int) {
        guard state.running else { return }
        if doorbell == 0 {
            if target == 0 { runCommands() }
        } else if (1...31).contains(target) {
            // Ringing a stopped endpoint restarts it (4.6.9); a halted one waits for Reset Endpoint.
            if state.slots[doorbell]?.endpoints[target]?.state == .stopped {
                state.slots[doorbell]?.endpoints[target]?.state = .running
                if let slot = state.slots[doorbell] {
                    setEndpointContext(slot, target, state: .running)
                }
            }
            var budget = Self.trbLimit
            if transfer(slot: doorbell, endpoint: target, budget: &budget) {
                serve(slot: doorbell, budget: &budget)
            }
        }
    }

    private func wake(port: Int) {
        registers.withLock {
            guard !stopped else { return }
            guard !isQuiesced else {
                deferredWakes.insert(port)
                return
            }
            serveWake(port)
            updateInterrupt()
        }
    }

    private func serve(port: Int) {
        var budget = Self.trbLimit
        for id in state.slots.keys.sorted() where state.slots[id]?.port == port {
            serve(slot: id, budget: &budget)
        }
    }

    // A transfer on one endpoint can ready another, as a command on a bulk OUT endpoint readies its data on the IN
    // one, so the slot's endpoints run until none has a TD its device takes. The control endpoint runs only for a
    // request its device had no answer to yet.
    private func serve(slot id: Int, budget: inout Int) {
        var progressed = true
        while progressed, budget > 0 {
            progressed = false
            for endpoint in (state.slots[id]?.endpoints.keys.sorted() ?? [])
            where endpoint > 1 || state.slots[id]?.endpoints[endpoint]?.isWaiting == true {
                if transfer(slot: id, endpoint: endpoint, budget: &budget) {
                    progressed = true
                }
            }
        }
    }

    // MARK: - Commands

    private func runCommands() {
        state.commandRingRunning = true
        var budget = Self.trbLimit
        while state.commandRingRunning, budget > 0,
            let trb = memory.trb(at: state.commandRing.dequeue), trb.cycle == state.commandRing.cycle
        {
            budget -= 1
            let address = state.commandRing.dequeue
            if trb.kind == .link {
                state.commandRing.dequeue = trb.parameter & ~0xF
                if trb.control & 0b10 != 0 { state.commandRing.cycle.toggle() }
                continue
            }
            state.commandRing.dequeue += 16
            let slot = Int(trb.control >> 24)
            let (code, completedSlot) = execute(trb, slot: slot, budget: &budget)
            var event = TRB.event(.commandCompletion, parameter: address, code: code)
            event.control |= UInt32(completedSlot) << 24
            post(event)
        }
    }

    private func execute(_ trb: TRB, slot id: Int, budget: inout Int) -> (Completion, Int) {
        switch trb.kind {
        case .enableSlot: return enableSlot()
        case .noOp: return (.success, 0)
        default: break
        }
        guard state.slots[id] != nil else { return (.slotNotEnabled, id) }
        let endpoint = Int(trb.control >> 16 & 0x1F)
        let input = trb.parameter & ~0xF
        let flag = trb.control & 1 << 9 != 0
        switch trb.kind {
        case .disableSlot:
            if let port = state.slots[id]?.port, port >= 1, state.owners[port - 1] == id {
                state.owners[port - 1] = nil
            }
            state.slots[id] = nil
            return (.success, id)
        case .addressDevice: return (addressDevice(id, input: input, blockSetAddress: flag), id)
        case .configureEndpoint: return (configureEndpoints(id, input: input, deconfigure: flag), id)
        case .evaluateContext: return (evaluateContext(id, input: input), id)
        case .resetEndpoint: return (resetEndpoint(id, endpoint), id)
        case .stopEndpoint: return (stopEndpoint(id, endpoint, budget: &budget), id)
        case .setDequeue: return (setDequeue(id, endpoint, trb.parameter), id)
        case .resetDevice: return (resetDevice(id), id)
        default: return (.trbError, id)
        }
    }

    private func enableSlot() -> (Completion, Int) {
        let enabled = min(Int(state.configuration & 0xFF), Self.slotCount)
        guard enabled > 0, let id = (1...enabled).first(where: { state.slots[$0] == nil }) else { return (.noSlots, 0) }
        state.slots[id] = Slot()
        return (.success, id)
    }

    // Address Device (4.6.5): the slot gets its output context, the root hub port and the default control endpoint.
    // An output context takes the room of all 32 contexts in RAM, as a restore requires, so that every context the slot
    // later writes is in RAM; one that is not is refused as a missing one is.
    private func addressDevice(_ id: Int, input: UInt64, blockSetAddress: Bool) -> Completion {
        let (entry, wraps) = state.contexts.addingReportingOverflow(UInt64(id) * 8)
        guard let drop = memory.load(UInt32.self, at: input), let add = memory.load(UInt32.self, at: input + 4),
            drop == 0, add == 0b11,
            let slotContext = memory.read(input + 0x20, count: 0x20),
            let controlContext = memory.read(input + 0x40, count: 0x20),
            !wraps, let output = memory.load(UInt64.self, at: entry), output != 0,
            memory.host(output, count: 0x20 * 32) != nil
        else { return .parameterError }
        let route = slotContext.dword(0) & 0xF_FFFF
        let port = Int(slotContext.dword(1) >> 16 & 0xFF)
        guard route == 0, port >= 1, port <= Self.portCount, devices[port - 1] != nil,
            state.ports[port - 1] & PortStatus.enabled != 0
        else {
            return .transactionError
        }
        let slotState: UInt32 = blockSetAddress ? 1 : 2
        let address: UInt32 = blockSetAddress ? 0 : UInt32(id)
        var slotOutput = slotContext
        slotOutput.setDword(3, address | slotState << 27)
        memory.write(slotOutput, at: output)
        let ring = Ring(dequeue: controlContext.qword(8) & ~0xF, cycle: controlContext.dword(2) & 1 != 0)
        var controlOutput = controlContext
        controlOutput.setDword(0, controlContext.dword(0) & ~0b111 | EndpointState.running.rawValue)
        memory.write(controlOutput, at: output + 0x20)
        state.slots[id] = Slot(port: port, context: output, endpoints: [1: Endpoint(state: .running, ring: ring)])
        // A device answers the address it was given last, so a slot that addressed it before hears nothing more.
        state.owners[port - 1] = id
        return .success
    }

    // Configure Endpoint (4.6.6).
    private func configureEndpoints(_ id: Int, input: UInt64, deconfigure: Bool) -> Completion {
        guard var slot = state.slots[id], slot.context != 0 else { return .contextStateError }
        if deconfigure {
            slot.endpoints = slot.endpoints.filter { $0.key == 1 }
            for endpoint in 2...31 {
                setEndpointContext(slot, endpoint, state: .disabled)
            }
            setSlotContext(slot, entries: 1, state: 2)
            state.slots[id] = slot
            return .success
        }
        guard let drop = memory.load(UInt32.self, at: input), let add = memory.load(UInt32.self, at: input + 4),
            let slotContext = memory.read(input + 0x20, count: 0x20)
        else { return .parameterError }
        for endpoint in 2...31 where drop & 1 << endpoint != 0 {
            slot.endpoints[endpoint] = nil
            setEndpointContext(slot, endpoint, state: .disabled)
        }
        for endpoint in 2...31 where add & 1 << endpoint != 0 {
            let address = input + 0x20 * UInt64(endpoint + 1)
            guard var context = memory.read(address, count: 0x20) else { return .parameterError }
            let ring = Ring(dequeue: context.qword(8) & ~0xF, cycle: context.dword(2) & 1 != 0)
            context.setDword(0, context.dword(0) & ~0b111 | EndpointState.running.rawValue)
            memory.write(context, at: slot.context + 0x20 * UInt64(endpoint))
            let type = context.dword(1) >> 3 & 0b111
            var configured = Endpoint(
                state: .running, ring: ring, interval: Self.interval(of: context), type: type,
                maxPayload: Self.maxPayload(of: context))
            if Self.isIsochronous(type) {
                configured.isochronous = Isochronous(
                    interval: 1 << Int(min(context.dword(0) >> 16 & 0xFF, 15)), fetched: ring)
            }
            slot.endpoints[endpoint] = configured
        }
        let entries = add & 1 != 0 ? slotContext.dword(0) >> 27 : UInt32(slot.endpoints.keys.max() ?? 1)
        setSlotContext(slot, entries: entries, state: slot.endpoints.count > 1 ? 3 : 2)
        state.slots[id] = slot
        return .success
    }

    private static func isIsochronous(_ type: UInt32) -> Bool {
        type == 1 || type == 5
    }

    // The most bytes a context may give an interval, 24 bits.
    private static let payloadLimit = 0xFF_FFFF

    // Max ESIT Payload (6.2.3.8), or what the packet size, burst and Mult give where software left it zero, at most
    // the 24 bits a restore takes.
    private static func maxPayload(of context: Data) -> Int {
        let payload = Int(context.dword(0) >> 24) << 16 | Int(context.dword(4) >> 16)
        guard payload == 0 else { return payload }
        let packet = Int(context.dword(1) >> 16)
        let burst = Int(context.dword(1) >> 8 & 0xFF) + 1
        let mult = Int(context.dword(0) >> 8 & 0b11) + 1
        return min(packet * burst * mult, payloadLimit)
    }

    // An interrupt endpoint's service interval, 2^Interval x 125 µs (6.2.3.6).
    private static func interval(of context: Data) -> Duration? {
        let type = context.dword(1) >> 3 & 0b111
        guard type == 3 || type == 7 else { return nil }
        return .microseconds(125 << Int(min(context.dword(0) >> 16 & 0xFF, 15)))
    }

    // Evaluate Context (4.6.7): the slot's exit latency and interrupter, and the control endpoint's packet size.
    private func evaluateContext(_ id: Int, input: UInt64) -> Completion {
        guard let slot = state.slots[id], slot.context != 0, let add = memory.load(UInt32.self, at: input + 4) else {
            return .contextStateError
        }
        if add & 1 != 0, let slotContext = memory.read(input + 0x20, count: 0x20),
            let current = memory.read(slot.context, count: 0x20)
        {
            var updated = current
            updated.setDword(1, current.dword(1) & ~0xFFFF | slotContext.dword(1) & 0xFFFF)
            updated.setDword(2, current.dword(2) & 0x3F_FFFF | slotContext.dword(2) & ~0x3F_FFFF)
            memory.write(updated, at: slot.context)
        }
        if add & 0b10 != 0, let control = memory.load(UInt32.self, at: input + 0x40 + 4),
            let current = memory.load(UInt32.self, at: slot.context + 0x20 + 4)
        {
            memory.store(current & 0xFFFF | control & 0xFFFF_0000, at: slot.context + 0x20 + 4)
        }
        return .success
    }

    private func resetEndpoint(_ id: Int, _ endpoint: Int) -> Completion {
        guard let slot = state.slots[id], var current = slot.endpoints[endpoint] else { return .endpointNotEnabled }
        guard current.state == .halted else { return .contextStateError }
        current.state = .stopped
        save(current, id, endpoint)
        return .success
    }

    // Stop Endpoint (4.6.9). Before the command completes, a Transfer Event tells where the endpoint stood: Stopped
    // with what its TRB had left for a TD its device had, Stopped - Length Invalid at the dequeue pointer for a TD
    // that had not started or a ring with none (a Force Stopped Event). Windows waits two seconds for that event
    // each time it cancels a transfer.
    private func stopEndpoint(_ id: Int, _ endpoint: Int, budget: inout Int) -> Completion {
        guard let slot = state.slots[id], var current = slot.endpoints[endpoint] else { return .endpointNotEnabled }
        guard current.state == .running else { return .contextStateError }
        current.state = .stopped
        var event = TRB.event(.transferEvent, parameter: current.ring.dequeue, code: .stoppedLengthInvalid)
        let limit = current.isochronous == nil ? Int.max : IsochronousSchedule.trbsPerTD
        if let td = fetchTD(current.ring, control: endpoint == 1, budget: &budget, limit: limit),
            let first = td.trbs.first
        {
            var stopped = first
            var before = 0
            for (address, trb) in td.trbs where trb.kind == .normal || trb.kind == .isoch {
                stopped = (address, trb)
                if current.progress < before + Int(trb.length) { break }
                before += Int(trb.length)
            }
            event.parameter = stopped.0
            if current.isWaiting || current.progress > 0 {
                let left = max(0, Int(stopped.1.length) - max(0, current.progress - before))
                event = TRB.event(.transferEvent, parameter: stopped.0, code: .stopped, length: UInt32(left))
            }
        }
        event.control |= UInt32(endpoint) << 16 | UInt32(id) << 24
        post(event)
        current.isWaiting = false
        current.isochronous?.restart(at: current.ring)
        save(current, id, endpoint)
        return .success
    }

    private func setDequeue(_ id: Int, _ endpoint: Int, _ pointer: UInt64) -> Completion {
        guard let slot = state.slots[id], var current = slot.endpoints[endpoint] else { return .endpointNotEnabled }
        guard current.state == .stopped || current.state == .error else { return .contextStateError }
        current.ring = Ring(dequeue: pointer & ~0xF, cycle: pointer & 1 != 0)
        current.progress = 0
        current.isWaiting = false
        current.isochronous?.restart(at: current.ring)
        // An endpoint in Error leaves it this way (4.6.10).
        current.state = .stopped
        save(current, id, endpoint)
        return .success
    }

    // Reset Device (4.6.11): the slot goes back to Default with only its control endpoint.
    private func resetDevice(_ id: Int) -> Completion {
        guard var slot = state.slots[id], slot.context != 0 else { return .contextStateError }
        for endpoint in slot.endpoints.keys where endpoint > 1 {
            setEndpointContext(slot, endpoint, state: .disabled)
        }
        slot.endpoints = slot.endpoints.filter { $0.key == 1 }
        setSlotContext(slot, entries: 1, state: 1)
        // The device has no address again.
        if let fourth = memory.load(UInt32.self, at: slot.context + 12) {
            memory.store(fourth & ~0xFF, at: slot.context + 12)
        }
        state.slots[id] = slot
        return .success
    }

    private func save(_ endpoint: Endpoint, _ id: Int, _ number: Int) {
        state.slots[id]?.endpoints[number] = endpoint
        guard let slot = state.slots[id] else { return }
        setEndpointContext(slot, number, state: endpoint.state, ring: endpoint.ring)
    }

    private func setEndpointContext(_ slot: Slot, _ endpoint: Int, state: EndpointState, ring: Ring? = nil) {
        let address = slot.context + 0x20 * UInt64(endpoint)
        if let current = memory.load(UInt32.self, at: address) {
            memory.store(current & ~0b111 | state.rawValue, at: address)
        }
        if let ring {
            memory.store(ring.dequeue | (ring.cycle ? 1 : 0), at: address + 8)
        }
    }

    private func setSlotContext(_ slot: Slot, entries: UInt32, state slotState: UInt32) {
        if let first = memory.load(UInt32.self, at: slot.context) {
            memory.store(first & 0x07FF_FFFF | entries << 27, at: slot.context)
        }
        if let fourth = memory.load(UInt32.self, at: slot.context + 12) {
            memory.store(fourth & 0x07FF_FFFF | slotState << 27, at: slot.context + 12)
        }
    }

    // MARK: - Transfers

    private enum Outcome {
        // The device has nothing yet; the TD waits on the ring.
        case pending
        case completed(Completion, actual: Int)
        case stalled
        // The bus failed the TD after `actual` bytes moved, and the endpoint halts on it (ADR-0192).
        case failed(Completion, actual: Int)
    }

    // Whether a TD completed or stalled.
    private func transfer(slot id: Int, endpoint number: Int, budget: inout Int) -> Bool {
        guard var slot = state.slots[id], var endpoint = slot.endpoints[number], endpoint.state == .running,
            slot.port >= 1, state.ports[slot.port - 1] & PortStatus.enabled != 0,
            state.ports[slot.port - 1] >> 5 & 0xF == LinkState.u0, let device = devices[slot.port - 1]
        else { return false }
        guard state.owners[slot.port - 1] == id else {
            return endUnanswered(slot: id, endpoint: number, budget: &budget)
        }
        // Isochronous data moves on the scheduler's thread at its time; a doorbell only judges (ADR-0099).
        if endpoint.isochronous != nil {
            judge(slot: id, endpoint: number, budget: &budget)
            return false
        }
        // A host polls an interrupt endpoint once per service interval (4.14.2), however fast its driver posts TDs.
        let now = endpoint.interval.map { _ in guestClock() }
        var progressed = false
        tds: while budget > 0, let td = fetchTD(endpoint.ring, control: number == 1, budget: &budget) {
            if let now, let due = endpoint.due, now < due {
                schedule(.service(slot: id, endpoint: number), in: due - now)
                break tds
            }
            let outcome =
                number == 1
                ? control(td.trbs, device) : data(td.trbs, device, endpoint: number, progress: &endpoint.progress)
            switch outcome {
            case .pending:
                endpoint.isWaiting = true
                break tds
            case .completed(let code, let actual):
                endpoint.ring = td.next
                endpoint.progress = 0
                endpoint.isWaiting = false
                if let now, let interval = endpoint.interval {
                    endpoint.due = now + interval
                }
                progressed = true
                report(td.trbs, slot: id, endpoint: number, code: code, actual: actual)
            case .stalled:
                // The endpoint halts on the TD, which software moves past with Set TR Dequeue Pointer (4.10.2.1).
                endpoint.state = .halted
                endpoint.progress = 0
                endpoint.isWaiting = false
                progressed = true
                report(td.trbs, slot: id, endpoint: number, code: .stall, actual: 0)
                break tds
            case .failed(let code, let actual):
                endpoint.state = .halted
                endpoint.progress = 0
                endpoint.isWaiting = false
                progressed = true
                report(td.trbs, slot: id, endpoint: number, code: code, actual: actual)
                break tds
            }
        }
        slot.endpoints[number] = endpoint
        state.slots[id] = slot
        if endpoint.state != .running {
            setEndpointContext(slot, number, state: endpoint.state, ring: endpoint.ring)
        }
        return progressed
    }

    // A slot whose device answers another slot's address since: its TD ends with a USB Transaction Error, as on a bus
    // where the device no longer answers. The endpoint halts, unless it is isochronous: that one goes on to its next
    // TD, and only a TD past its TRB cap ends with TRB Error and puts it in Error (ADR-0099 points 4 and 5).
    private func endUnanswered(slot id: Int, endpoint number: Int, budget: inout Int) -> Bool {
        guard let slot = state.slots[id], var endpoint = slot.endpoints[number] else { return false }
        let isochronous = endpoint.isochronous != nil
        guard
            let td = fetchTD(
                endpoint.ring, control: number == 1, budget: &budget,
                limit: isochronous ? IsochronousSchedule.trbsPerTD : .max)
        else { return false }
        if isochronous {
            guard td.trbs.count <= IsochronousSchedule.trbsPerTD else {
                failIsochronous(td.trbs, slot: id, endpoint: number)
                return true
            }
            endpoint.ring = td.next
            endpoint.isochronous?.restart(at: td.next)
            state.slots[id]?.endpoints[number] = endpoint
            report(td.trbs, slot: id, endpoint: number, code: .transactionError, actual: 0)
            return true
        }
        endpoint.state = .halted
        endpoint.progress = 0
        endpoint.isWaiting = false
        state.slots[id]?.endpoints[number] = endpoint
        setEndpointContext(slot, number, state: .halted, ring: endpoint.ring)
        report(td.trbs, slot: id, endpoint: number, code: .transactionError, actual: 0)
        return true
    }

    // Nil until software has written the whole TD, or once it has taken all of `budget`, one for each TRB it fetches,
    // Link TRBs among them; a control TD runs from Setup to Status Stage (4.11.2.2). Past `limit` TRBs it ends there,
    // with one more than the limit.
    private func fetchTD(_ ring: Ring, control: Bool, budget: inout Int, limit: Int = .max) -> (
        trbs: [(UInt64, TRB)], next: Ring
    )? {
        var ring = ring
        var trbs: [(UInt64, TRB)] = []
        var statusStage = false
        while budget > 0, let trb = memory.trb(at: ring.dequeue), trb.cycle == ring.cycle {
            budget -= 1
            if trb.kind == .link {
                ring.dequeue = trb.parameter & ~0xF
                if trb.control & 0b10 != 0 { ring.cycle.toggle() }
                continue
            }
            trbs.append((ring.dequeue, trb))
            ring.dequeue += 16
            if trbs.count > limit { return (trbs, ring) }
            statusStage = statusStage || trb.kind == .status
            // A Status Stage may chain an Event Data TRB, which then ends the TD.
            let inControl = control && trbs[0].1.kind == .setup && !statusStage
            if !trb.chain && !inControl {
                return (trbs, ring)
            }
        }
        return nil
    }

    private func control(_ trbs: [(UInt64, TRB)], _ device: any USBDevice) -> Outcome {
        guard let setupTRB = trbs.first?.1, setupTRB.kind == .setup, setupTRB.control & TRB.immediate != 0 else {
            return .completed(.trbError, actual: 0)
        }
        let setup = USBSetup(packet: setupTRB.parameter)
        let buffers = trbs.dropFirst().map(\.1).filter { $0.kind == .data || $0.kind == .normal }
        if setup.isIn {
            let transfer = device.controlTransfer(setup, data: Data())
            guard case .completed(let reply) = transfer else { return Self.outcome(of: transfer) }
            guard let actual = scatter(reply, into: buffers) else { return .completed(.trbError, actual: 0) }
            return .completed(.success, actual: actual)
        }
        // The device takes no more than the wLength its setup names, as QEMU's do, however long the data stage is.
        guard let data = gather(buffers, count: Int(setup.length)) else { return .completed(.trbError, actual: 0) }
        let transfer = device.controlTransfer(setup, data: data)
        guard case .completed = transfer else { return Self.outcome(of: transfer) }
        return .completed(.success, actual: data.count)
    }

    // A transfer that moved no data.
    private static func outcome(of transfer: USBTransfer) -> Outcome {
        switch transfer {
        case .pending: .pending
        case .stalled: .stalled
        case .failed(let failure): .failed(failure.completion, actual: 0)
        case .completed: .completed(.success, actual: 0)
        }
    }

    // A bulk or interrupt TD; odd device context indexes are IN endpoints. An IN TD ends at a short part.
    private func data(_ trbs: [(UInt64, TRB)], _ device: any USBDevice, endpoint: Int, progress: inout Int) -> Outcome {
        // Isoch TRBs go only on the isochronous endpoints a device declares (ADR-0099).
        guard !trbs.contains(where: { $0.1.kind == .isoch }) else { return .completed(.trbError, actual: 0) }
        let buffers = trbs.map(\.1).filter { $0.kind == .normal }
        let total = buffers.reduce(0) { $0 + Int($1.length) }
        // Software rewrote the TD shorter while its device was part way through it.
        guard progress <= total else { return .completed(.trbError, actual: total) }
        let isIn = endpoint % 2 == 1
        repeat {
            let count = min(total - progress, Self.transferPart)
            let result: USBTransfer
            if isIn {
                result = device.transferIn(endpoint: endpoint / 2, length: count)
            } else {
                guard let part = gather(buffers, from: progress, count: count) else {
                    return .completed(.trbError, actual: progress)
                }
                result = device.transferOut(endpoint: endpoint / 2, data: part)
            }
            switch result {
            case .pending:
                return .pending
            case .stalled:
                return .stalled
            case .failed(let failure):
                return .failed(failure.completion, actual: progress)
            case .completed(let part):
                guard isIn else {
                    progress += count
                    continue
                }
                guard let written = scatter(part.prefix(count), into: buffers, at: progress) else {
                    return .completed(.trbError, actual: progress)
                }
                progress += written
                if part.count < count {
                    return .completed(.success, actual: progress)
                }
            }
        } while progress < total
        return .completed(.success, actual: progress)
    }

    // Writes `data` from byte `start` of the buffers on, as far as they reach; nil at a buffer outside RAM, as
    // `gather` gives for one it cannot read. An address that wraps past 2^64 is outside RAM.
    private func scatter(_ data: Data, into buffers: [TRB], at start: Int = 0) -> Int? {
        var position = 0
        var written = 0
        for trb in buffers where written < data.count {
            let length = Int(trb.length)
            let skip = max(0, start + written - position)
            if skip < length {
                let count = min(length - skip, data.count - written)
                let part = data.subdata(in: data.startIndex + written..<data.startIndex + written + count)
                let (address, wraps) = trb.parameter.addingReportingOverflow(UInt64(skip))
                guard !wraps, memory.write(part, at: address) else { return nil }
                written += count
            }
            position += length
        }
        return written
    }

    // Reads `count` bytes from byte `start` of the buffers on, or all of them.
    private func gather(_ buffers: [TRB], from start: Int = 0, count: Int? = nil) -> Data? {
        var data = Data()
        var position = 0
        for trb in buffers {
            let length = Int(trb.length)
            let lower = max(start, position)
            let upper = count.map { min(start + $0, position + length) } ?? position + length
            if lower < upper {
                if trb.control & TRB.immediate != 0 {
                    let bytes = withUnsafeBytes(of: trb.parameter.littleEndian) { Array($0) }
                    data.append(contentsOf: bytes[min(lower - position, 8)..<min(upper - position, 8)])
                } else {
                    let (address, wraps) = trb.parameter.addingReportingOverflow(UInt64(lower - position))
                    guard !wraps, let part = memory.read(address, count: upper - lower) else { return nil }
                    data.append(part)
                }
            }
            position += length
        }
        return data
    }

    // One Transfer Event per stage, at the first TRB that asks for it (4.10.1).
    private func report(_ trbs: [(UInt64, TRB)], slot: Int, endpoint: Int, code: Completion, actual: Int) {
        var left = actual
        var reported = false
        var short = false
        var eventDataLength = 0
        for (address, trb) in trbs {
            var chunk = 0
            switch trb.kind {
            case .setup:
                chunk = min(8, Int(trb.length))
            case .data, .normal, .isoch:
                chunk = Int(trb.length)
                if chunk > left {
                    chunk = left
                    if code == .success { short = true }
                }
                left -= chunk
                eventDataLength += chunk
            case .status:
                reported = false
                short = false
            default:
                break
            }
            let asks = trb.control & TRB.interruptOnCompletion != 0 || short && trb.control & TRB.interruptOnShort != 0
            if !reported, asks || code != .success && left == 0 {
                var event = TRB.event(
                    .transferEvent, parameter: address, code: code == .success && short ? .shortPacket : code,
                    length: UInt32(Int(trb.length) - chunk))
                if trb.kind == .eventData {
                    event.parameter = trb.parameter
                    event.status = event.status & 0xFF00_0000 | UInt32(eventDataLength & 0xFF_FFFF)
                    event.control |= 1 << 2
                    eventDataLength = 0
                }
                event.control |= UInt32(endpoint) << 16 | UInt32(slot) << 24
                post(event, interrupt: trb.control & TRB.blockEventInterrupt == 0)
                reported = true
                if code != .success { return }
            }
            if trb.kind == .setup {
                reported = false
                short = false
            }
        }
    }

    // MARK: - Isochronous transfers (ADR-0099)

    // The endpoint's address as the device's descriptors give it, from its device context index.
    private static func address(of number: Int) -> UInt8 {
        UInt8(number / 2) | (number % 2 == 1 ? 0x80 : 0)
    }

    // The endpoint as the port's device declares it in its current alternate settings; nil where it declares none.
    private func declared(port: Int, endpoint number: Int) -> (any USBIsochronousDevice, USBIsochronousEndpoint)? {
        guard port >= 1, let device = devices[port - 1] as? any USBIsochronousDevice,
            let endpoint = device.isochronousEndpoints()[Self.address(of: number)]
        else { return nil }
        return (device, endpoint)
    }

    // Each TRB's kind, its length but an Event Data TRB's, and the flags that decide its Transfer Events, as software
    // wrote them: how a short IN packet reaches the driver depends on them (4.10.1.1).
    static func shape(of trbs: [(UInt64, TRB)]) -> String {
        trbs.map { _, trb in
            var words = [trb.kind.map { "\($0)" } ?? "type \(trb.control >> 10 & 0x3F)"]
            if trb.kind != .eventData { words.append("\(trb.length)") }
            for (flag, name) in [
                (TRB.interruptOnCompletion, "IOC"), (TRB.interruptOnShort, "ISP"), (TRB.blockEventInterrupt, "BEI"),
            ] where trb.control & flag != 0 {
                words.append(name)
            }
            return words.joined(separator: " ")
        }.joined(separator: ", ")
    }

    // An Isoch TRB, then Normal and Event Data TRBs (4.11.2.3).
    private static func isIsochronousTD(_ trbs: [(UInt64, TRB)]) -> Bool {
        trbs.first?.1.kind == .isoch && trbs.dropFirst().allSatisfy { $0.1.kind == .normal || $0.1.kind == .eventData }
    }

    // Judges the TDs written since, as a controller judges a TD when it fetches it: against MFINDEX now, so that a
    // late scheduler turns none into Missed Service. Each breaks no bound or ends with TRB Error.
    private func judge(slot id: Int, endpoint number: Int, budget: inout Int) {
        guard let slot = state.slots[id], var endpoint = slot.endpoints[number], endpoint.state == .running,
            var isochronous = endpoint.isochronous, state.started != nil
        else { return }
        let now = microframe(now: guestClock())
        let declared = declared(port: slot.port, endpoint: number)?.1
        let bytes = declared.map {
            IsochronousSchedule.byteLimit(maxPayload: endpoint.maxPayload, packetSize: $0.packetSize)
        }
        let interval = IsochronousSchedule.interval(
            context: isochronous.interval, descriptor: declared?.interval ?? 1)
        var earliest: Int64?
        while budget > 0, isochronous.judged.count < IsochronousSchedule.judgedLimit,
            let td = fetchTD(
                isochronous.fetched, control: false, budget: &budget, limit: IsochronousSchedule.trbsPerTD)
        {
            var placement = IsochronousSchedule.Placement.invalid
            let length = td.trbs.reduce(0) { $1.1.kind == .eventData ? $0 : $0 + Int($1.1.length) }
            if let bytes, td.trbs.count <= IsochronousSchedule.trbsPerTD, Self.isIsochronousTD(td.trbs), length <= bytes
            {
                let first = td.trbs[0].1
                let starts = isochronous.last == nil
                placement = IsochronousSchedule.place(
                    isSIA: first.control & TRB.startASAP != 0, frameID: Int(first.control >> 20 & 0x7FF),
                    last: isochronous.last, rung: now, interval: interval)
                if case .at(let target) = placement {
                    isochronous.last = target
                    earliest = min(earliest ?? target, target)
                    if starts {
                        let kind = first.control & TRB.startASAP != 0 ? "SIA" : "Frame ID"
                        logLink(
                            "xHCI slot \(id) endpoint \(number) starts a stream with \(kind), \(target - now) "
                                + "microframes ahead; its first TD: \(Self.shape(of: td.trbs))")
                    }
                }
            }
            isochronous.judged.append(JudgedTD(placement: placement, trbs: td.trbs, next: td.next))
            isochronous.fetched = td.next
            if placement == .invalid { break }
        }
        endpoint.isochronous = isochronous
        state.slots[id]?.endpoints[number] = endpoint
        settle(slot: id, endpoint: number)
        if let earliest, let target = guestTime(ofMicroframe: earliest) {
            scheduler?.wake(for: target)
        }
    }

    // Reports the TDs at the head that move no data, in ring order: Missed Service, and TRB Error, which leaves the
    // endpoint in Error until software moves its dequeue pointer.
    private func settle(slot id: Int, endpoint number: Int) {
        while let endpoint = state.slots[id]?.endpoints[number], endpoint.state == .running,
            let head = endpoint.isochronous?.judged.first
        {
            switch head.placement {
            case .at:
                return
            case .missed:
                state.slots[id]?.endpoints[number]?.isochronous?.judged.removeFirst()
                state.slots[id]?.endpoints[number]?.ring = head.next
                reportMissed(head, slot: id, endpoint: number, count: 1)
            case .invalid:
                failIsochronous(head.trbs, slot: id, endpoint: number)
                return
            }
        }
    }

    private func failIsochronous(_ trbs: [(UInt64, TRB)], slot id: Int, endpoint number: Int) {
        guard let slot = state.slots[id], var endpoint = slot.endpoints[number] else { return }
        endpoint.state = .error
        endpoint.isochronous?.restart(at: endpoint.ring)
        state.slots[id]?.endpoints[number] = endpoint
        setEndpointContext(slot, number, state: .error, ring: endpoint.ring)
        report(trbs, slot: id, endpoint: number, code: .trbError, actual: 0)
    }

    // One event for TDs skipped together, at the last one's last TRB.
    private func reportMissed(_ last: JudgedTD, slot id: Int, endpoint number: Int, count: Int) {
        var event = TRB.event(.transferEvent, parameter: last.trbs.last?.0 ?? 0, code: .missedService)
        event.control |= UInt32(number) << 16 | UInt32(id) << 24
        post(event)
        if let port = state.slots[id]?.port, let device = devices[port - 1] as? any USBIsochronousDevice {
            device.missedService(endpoint: Self.address(of: number), count: count)
        }
    }

    // One wake of the scheduler: devices read what may wait outside the lock, then due TDs move under it. The next
    // target by the guest's counter, or nil when nothing waits for a time.
    func serviceIsochronous() -> Duration? {
        for device in isochronousDevices {
            device.prepare()
        }
        return registers.withLock {
            let next = serveIsochronous()
            updateInterrupt()
            return next
        }
    }

    private func serveIsochronous() -> Duration? {
        guard !stopped, !isQuiesced, state.running, let started = state.started else { return nil }
        // Nothing moves while events wait for room; `flushEvents` wakes the scheduler.
        guard !eventsBackUp else {
            state.isochronousHeld = true
            return nil
        }
        let guestNow = guestClock()
        let now = Self.microframes(in: guestNow - started)
        let skipping = state.isochronousHeld
        state.isochronousHeld = false
        var budget = IsochronousSchedule.trbsPerWake
        // What the wake fetches to judge, Link TRBs among them, for every endpoint together.
        var judging = IsochronousSchedule.trbsPerWake
        var next: Int64?
        var latest: Int64?
        for id in state.slots.keys.sorted() {
            guard let slot = state.slots[id], slot.port >= 1, state.owners[slot.port - 1] == id,
                state.ports[slot.port - 1] & PortStatus.enabled != 0,
                state.ports[slot.port - 1] >> 5 & 0xF == LinkState.u0
            else { continue }
            for number in slot.endpoints.keys.sorted() where slot.endpoints[number]?.isochronous != nil {
                // An endpoint its device does not declare takes no TD here; a doorbell ends one with TRB Error.
                if declared(port: slot.port, endpoint: number) != nil {
                    judge(slot: id, endpoint: number, budget: &judging)
                }
                if skipping {
                    skip(slot: id, endpoint: number, before: now)
                }
                let served = serve(slot: id, endpoint: number, at: now, budget: &budget)
                if let target = served.next { next = min(next ?? target, target) }
                if let late = served.oldest { latest = min(latest ?? late, late) }
            }
        }
        if let latest {
            let lateness = (guestNow - (started + .microseconds(latest * 125))) / .microseconds(1)
            Self.logger.debug("xHCI isochronous wake \(Int(lateness)) µs after its earliest target")
        }
        guard let next else { return nil }
        // The wake's budget ran out: the rest goes on at once.
        return budget > 0 ? guestTime(ofMicroframe: next) : guestNow
    }

    // Moves the endpoint's TDs that are due, however late the wake; reports an empty ring once at its service time.
    private func serve(slot id: Int, endpoint number: Int, at now: Int64, budget: inout Int)
        -> (next: Int64?, oldest: Int64?)
    {
        var oldest: Int64?
        while budget > 0 {
            settle(slot: id, endpoint: number)
            guard let slot = state.slots[id], let endpoint = slot.endpoints[number], endpoint.state == .running,
                let isochronous = endpoint.isochronous
            else { return (nil, oldest) }
            guard let head = isochronous.judged.first, case .at(let target) = head.placement else {
                return (emptyRing(slot: id, endpoint: number, at: now), oldest)
            }
            if target > now { return (target, oldest) }
            // Checked as it moves too: software may have set another alternate since it rang.
            guard let (device, _) = declared(port: slot.port, endpoint: number) else {
                failIsochronous(head.trbs, slot: id, endpoint: number)
                return (nil, oldest)
            }
            oldest = oldest ?? target
            budget -= head.trbs.count
            state.slots[id]?.endpoints[number]?.isochronous?.judged.removeFirst()
            state.slots[id]?.endpoints[number]?.ring = head.next
            move(head, slot: id, endpoint: number, device: device)
        }
        return (now, oldest)
    }

    // The ring had no TD for the interval after the last one: one Ring Underrun or Overrun, and the next TD starts
    // the stream again from its doorbell (4.10.3.1).
    private func emptyRing(slot id: Int, endpoint number: Int, at now: Int64) -> Int64? {
        guard let endpoint = state.slots[id]?.endpoints[number], let isochronous = endpoint.isochronous,
            let last = isochronous.last
        else { return nil }
        let declared = declared(port: state.slots[id]?.port ?? 0, endpoint: number)?.1
        let service =
            last
            + Int64(
                IsochronousSchedule.interval(
                    context: isochronous.interval, descriptor: declared?.interval ?? 1))
        guard now >= service else { return service }
        state.slots[id]?.endpoints[number]?.isochronous?.last = nil
        var event = TRB.event(
            .transferEvent, parameter: 0, code: number % 2 == 1 ? .ringOverrun : .ringUnderrun)
        event.control |= UInt32(number) << 16 | UInt32(id) << 24
        post(event)
        return nil
    }

    // After events waited for room: the TDs whose time passed go, with one Missed Service.
    private func skip(slot id: Int, endpoint number: Int, before now: Int64) {
        guard var isochronous = state.slots[id]?.endpoints[number]?.isochronous else { return }
        var skipped: JudgedTD?
        var count = 0
        while let head = isochronous.judged.first, case .at(let target) = head.placement, target < now {
            isochronous.judged.removeFirst()
            skipped = head
            count += 1
        }
        guard let skipped else { return }
        state.slots[id]?.endpoints[number]?.isochronous = isochronous
        state.slots[id]?.endpoints[number]?.ring = skipped.next
        reportMissed(skipped, slot: id, endpoint: number, count: count)
    }

    // One packet each way; an IN TD ends short when the device has less, and a TD with a buffer outside RAM ends with
    // TRB Error. A packet the device had no time for gets Missed Service, one the bus failed USB Transaction Error,
    // and an IN packet past the TD's room Isoch Buffer Overrun (6.4.5); the endpoint goes on after each (ADR-0208).
    private func move(_ td: JudgedTD, slot id: Int, endpoint number: Int, device: any USBIsochronousDevice) {
        let buffers = td.trbs.map(\.1).filter { $0.kind == .isoch || $0.kind == .normal }
        let total = buffers.reduce(0) { $0 + Int($1.length) }
        let address = Self.address(of: number)
        let result: USBIsochronousResult
        if number % 2 == 1 {
            result = device.isochronousIn(endpoint: address, maximum: total)
        } else if let data = gather(buffers) {
            result = device.isochronousOut(endpoint: address, data: data)
        } else {
            report(td.trbs, slot: id, endpoint: number, code: .trbError, actual: 0)
            return
        }
        switch result {
        case .moved(let data) where number % 2 == 1:
            if let actual = scatter(data.prefix(total), into: buffers) {
                let code: Completion = data.count > total ? .isochBufferOverrun : .success
                report(td.trbs, slot: id, endpoint: number, code: code, actual: actual)
            } else {
                report(td.trbs, slot: id, endpoint: number, code: .trbError, actual: 0)
            }
        case .moved:
            report(td.trbs, slot: id, endpoint: number, code: .success, actual: total)
        case .missed:
            var event = TRB.event(.transferEvent, parameter: td.trbs.last?.0 ?? 0, code: .missedService)
            event.control |= UInt32(number) << 16 | UInt32(id) << 24
            post(event)
        case .failed:
            report(td.trbs, slot: id, endpoint: number, code: .transactionError, actual: 0)
        }
    }
}

// A Transfer Request Block (4.11, 6.4).
struct TRB: Equatable {
    var parameter: UInt64
    var status: UInt32
    var control: UInt32

    enum Kind: UInt32 {
        case normal = 1
        case setup, data, status, isoch
        case link = 6
        case eventData
        case enableSlot = 9
        case disableSlot, addressDevice, configureEndpoint, evaluateContext, resetEndpoint
        case stopEndpoint, setDequeue, resetDevice
        case noOp = 23
        case transferEvent = 32
        case commandCompletion, portStatusChange
        case mfindexWrap = 39
    }

    // An Isoch TRB's Start Isoch ASAP, and its Frame ID in bits 30:20 (6.4.1.3).
    static let startASAP: UInt32 = 1 << 31
    static let interruptOnShort: UInt32 = 1 << 2
    static let chained: UInt32 = 1 << 4
    static let interruptOnCompletion: UInt32 = 1 << 5
    static let immediate: UInt32 = 1 << 6
    static let blockEventInterrupt: UInt32 = 1 << 9

    var kind: Kind? { Kind(rawValue: control >> 10 & 0x3F) }
    var cycle: Bool { control & 1 != 0 }
    var chain: Bool { control & Self.chained != 0 }
    var length: UInt32 { status & 0x1_FFFF }

    fileprivate static func event(
        _ kind: Kind, parameter: UInt64, code: XHCIController.Completion, length: UInt32 = 0
    ) -> TRB {
        TRB(parameter: parameter, status: code.rawValue << 24 | length & 0xFF_FFFF, control: kind.rawValue << 10)
    }
}

extension USBTransferFailure {
    fileprivate var completion: XHCIController.Completion {
        switch self {
        case .babble: .babbleDetected
        case .transaction: .transactionError
        }
    }
}

extension GuestMemory {
    fileprivate func trb(at address: UInt64) -> TRB? {
        guard let control = load(UInt32.self, at: address + 12) else { return nil }
        atomicMemoryFence(ordering: .acquiring)
        guard let parameter = load(UInt64.self, at: address), let status = load(UInt32.self, at: address + 8) else {
            return nil
        }
        return TRB(parameter: parameter, status: status, control: control)
    }

    // The cycle bit goes last, so that software polling the ring never sees a half-written event.
    fileprivate func write(_ trb: TRB, at address: UInt64, cycle: Bool) {
        store(trb.parameter, at: address)
        store(trb.status, at: address + 8)
        atomicMemoryFence(ordering: .releasing)
        store(trb.control & ~1 | (cycle ? 1 : 0), at: address + 12)
    }
}

extension Data {
    fileprivate func dword(_ index: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)) }
    }

    fileprivate func qword(_ offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    fileprivate mutating func setDword(_ index: Int, _ value: UInt32) {
        withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: index * 4, as: UInt32.self) }
    }
}
