import Foundation
import Synchronization
import os

// An xHCI 1.2 controller with USB 2.0 root hub ports and one interrupter; section numbers are the specification's.
final class XHCIController: PCIFunction, StatefulDevice, @unchecked Sendable {
    // `state`, `stopped`, `checks` and `linkLines` are guarded by `registers`.
    static let portCount = 8
    static let slotCount = 16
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
    private let devices: [any USBDevice]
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

    init(
        memory: GuestMemory, devices: [any USBDevice], interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void,
        guestClock: @escaping @Sendable () -> Duration,
        after: (@Sendable (Duration, @escaping @Sendable () -> Void) -> Void)? = nil,
        notice: (@Sendable (String) -> Void)? = nil
    ) {
        precondition(devices.count <= Self.portCount)
        self.memory = memory
        self.devices = devices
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
            interruptLine: interruptLine,
            sendMessage: sendMessage)
        registers.withLock { resetController() }
        for (index, device) in devices.enumerated() {
            device.connect { [weak self] in self?.wake(port: index + 1) }
        }
    }

    override func resetDevice() {
        registers.withLock { resetController() }
    }

    // Before guest memory goes: from here on no device wake or check writes to it, and the devices' readers end.
    func stop() {
        registers.withLock { stopped = true }
        for device in devices {
            device.stop()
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
            updateInterrupt()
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

    struct SavedInterrupter: Codable, Equatable, Sendable {
        var management: UInt32
        var moderation: UInt32
        var tableSize: UInt32
        var tableBase: UInt64
        var dequeue: UInt64
        var segments: [SavedSegment]
        var segment: Int
        var index: Int
        var cycle: Bool
        var backlog: [SavedEvent]
    }

    // The registers, the command ring, the slots with their endpoints' progress, the interrupter with the events that
    // wait for room, how far the microframe index had counted, and each port's device. Times by the guest's counter
    // go on from the saved counter as they are.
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
        var microframes: Duration?
        var suspendedAt: [Duration?]
        var devices: [DeviceState]
    }

    func capture() throws -> DeviceState {
        let function = capturedFunction()
        let (saved, devices) = registers.withLock { () -> (SavedState, [any USBDevice]) in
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
                                interval: endpoint.interval, due: endpoint.due)
                        })
                },
                interrupter: SavedInterrupter(
                    management: interrupter.management, moderation: interrupter.moderation,
                    tableSize: interrupter.tableSize, tableBase: interrupter.tableBase, dequeue: interrupter.dequeue,
                    segments: interrupter.segments.map { SavedSegment(base: $0.base, size: $0.size) },
                    segment: interrupter.segment,
                    index: interrupter.index, cycle: interrupter.cycle,
                    backlog: interrupter.backlog.map {
                        SavedEvent(
                            parameter: $0.0.parameter, status: $0.0.status, control: $0.0.control,
                            interrupt: $0.interrupt)
                    }),
                microframes: state.started.map { ContinuousClock.now - $0 }, suspendedAt: state.suspendedAt,
                devices: [])
            return (saved, devices)
        }
        var withDevices = saved
        withDevices.devices = try devices.map { try $0.capture() }
        return .xhci(withDevices)
    }

    // As the guest's commands could have left it, each value checked as a command checks it. The controller stays
    // quiesced until `resume`, which looks at every port as a device's wake does.
    func restore(_ saved: DeviceState) throws {
        guard case .xhci(let saved) = saved else { throw DeviceState.mismatch("the USB controller", saved) }
        let name = "the USB controller"
        func check(_ condition: Bool, _ problem: String) throws {
            if !condition { throw DeviceState.invalid(name, problem) }
        }
        try check(saved.devices.count == devices.count, "had \(saved.devices.count) devices and has \(devices.count)")
        try check(
            saved.ports.count == Self.portCount && saved.suspendedAt.count == Self.portCount,
            "has another number of ports")
        let entries = 1 << Self.segmentTableMax
        let saving = saved.interrupter
        try check(
            saving.segments.count <= entries && saving.backlog.count <= Self.backlogLimit
                && saving.segments.allSatisfy { (16...4096).contains($0.size) }
                && (saving.segments.isEmpty
                    || saving.segments.indices.contains(saving.segment)
                        && (0..<saving.segments[saving.segment].size).contains(saving.index)),
            "has an event ring it cannot have")
        var interrupter = Interrupter()
        interrupter.management = saving.management
        interrupter.moderation = saving.moderation
        interrupter.tableSize = saving.tableSize
        interrupter.tableBase = saving.tableBase
        interrupter.dequeue = saving.dequeue
        for segment in saving.segments {
            try check(memory.host(segment.base, count: segment.size * 16) != nil, "has an event ring outside memory")
            interrupter.segments.append((segment.base, segment.size))
        }
        interrupter.segment = saving.segment
        interrupter.index = saving.index
        interrupter.cycle = saving.cycle
        interrupter.backlog = saving.backlog.map {
            (TRB(parameter: $0.parameter, status: $0.status, control: $0.control), $0.interrupt)
        }
        var slots: [Int: Slot] = [:]
        for slot in saved.slots {
            try check(
                (1...Self.slotCount).contains(slot.id) && slots[slot.id] == nil
                    && (slot.port == 0 && slot.context == 0 && slot.endpoints.isEmpty
                        || (1...devices.count).contains(slot.port))
                    && (slot.context == 0 || memory.host(slot.context, count: 0x20 * 32) != nil),
                "has slot \(slot.id) of a shape it cannot have")
            var endpoints: [Int: Endpoint] = [:]
            for endpoint in slot.endpoints {
                guard (1...31).contains(endpoint.number), endpoints[endpoint.number] == nil, endpoint.progress >= 0,
                    let state = EndpointState(rawValue: endpoint.state), state != .disabled
                else { throw DeviceState.invalid(name, "has an endpoint of slot \(slot.id) it cannot have") }
                endpoints[endpoint.number] = Endpoint(
                    state: state, ring: Ring(dequeue: endpoint.ring.dequeue, cycle: endpoint.ring.cycle),
                    progress: endpoint.progress, isWaiting: endpoint.isWaiting, interval: endpoint.interval,
                    due: endpoint.due)
            }
            slots[slot.id] = Slot(port: slot.port, context: slot.context, endpoints: endpoints)
        }
        try restoreFunction(saved.function)
        for (device, state) in zip(devices, saved.devices) {
            try device.restore(state)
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
            restored.started = saved.microframes.map { ContinuousClock.now - $0 }
            restored.suspendedAt = saved.suspendedAt
            state = restored
            for (index, since) in saved.suspendedAt.enumerated() where since != nil && devices.indices.contains(index) {
                devices[index].setSuspended(true)
                let wakeup = devices[index].isRemoteWakeupEnabled ? "on" : "off"
                logLink("xHCI port \(index + 1) restored in U3, remote wakeup \(wakeup)")
            }
            isQuiesced = true
            deferredWakes = Set(1...max(1, devices.count))
        }
    }

    // Events that wait for room on the event ring: a driver that reads none still gets its ports' changes, up to the
    // limit, past which the next are lost.
    private static let backlogLimit = 4096

    // With `registers` held: what a device's wake does.
    private func serveWake(_ port: Int) {
        guard devices.indices.contains(port - 1) else { return }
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
    }

    // Work that waits for the guest's counter.
    private enum Check: Hashable {
        case wakeup(port: Int)
        case service(slot: Int, endpoint: Int)
    }

    private struct Slot {
        var port = 0
        var context: UInt64 = 0
        var endpoints: [Int: Endpoint] = [:]
    }

    private struct Interrupter {
        var management: UInt32 = 0
        var moderation: UInt32 = 0x0FA0
        var tableSize: UInt32 = 0
        var tableBase: UInt64 = 0
        var dequeue: UInt64 = 0
        var segments: [(base: UInt64, size: Int)] = []
        var segment = 0
        var index = 0
        var cycle = true
        // Events that wait for room on a full event ring (4.9.4).
        var backlog: [(TRB, interrupt: Bool)] = []

        var enqueue: UInt64 { segments[segment].base + UInt64(index * 16) }

        var next: (segment: Int, index: Int) {
            index + 1 < segments[segment].size ? (segment, index + 1) : ((segment + 1) % segments.count, 0)
        }

        var isFull: Bool {
            let next = next
            return segments[next.segment].base + UInt64(next.index * 16) == dequeue & ~0xF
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
        var started: ContinuousClock.Instant?
        // When the guest put each port in U3, by its counter, while the port's device is suspended.
        var suspendedAt: [Duration?] = Array(repeating: nil, count: XHCIController.portCount)

        var running: Bool { command & 1 != 0 }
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
        static let resetChange: UInt32 = 1 << 21
        static let linkChange: UInt32 = 1 << 22
        static let changes: UInt32 = 0x7F << 17
        static let wakeEnables: UInt32 = 0b111 << 25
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
        case transactionError = 4
        case trbError = 5
        case stall = 6
        case noSlots = 9
        case slotNotEnabled = 11
        case endpointNotEnabled = 12
        case shortPacket = 13
        case parameterError = 17
        case contextStateError = 19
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
            guard let device = devices.indices.contains(index) ? devices[index] : nil else {
                return PortStatus.power | LinkState.rxDetect << 5
            }
            device.reset()
            return PortStatus.connected | PortStatus.power | PortStatus.connectChange | LinkState.polling << 5
                | device.speed << 10
        }
        state = State(ports: ports)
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
        // HCSPARAMS2: up to 2^ERST Max event ring segments.
        case 0x08: value = UInt32(Self.segmentTableMax) << 4
        case 0x0C: value = 0
        // HCCPARAMS1: 64-bit addresses, no secondary stream IDs, extended capabilities from 0x20.
        case 0x10: value = 1 | 1 << 7 | UInt32(0x20 >> 2) << 16
        case 0x14: value = UInt32(Self.doorbells)
        case 0x18: value = UInt32(Self.runtime)
        case 0x1C: value = 0
        // Supported Protocol capability (7.2): USB 2.0 on every port, with the default speed IDs.
        case 0x20: value = 0x0200_0002
        case 0x24: value = 0x2042_5355
        case 0x28: value = UInt32(Self.portCount) << 8 | 1
        case 0x2C: value = 0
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
        // Run/Stop, Interrupter Enable, Host System Error Enable and Enable Wrap Event; CSS and CRS save nothing.
        state.command = value & (1 | 1 << 2 | 1 << 3 | 1 << 10)
        if state.running, !wasRunning {
            state.status &= ~Status.halted
            state.started = .now
            // Change bits set while halted, such as CSC after a reset, post their events now (4.19.2, 4.19.4).
            for number in 1...Self.portCount where state.ports[number - 1] & PortStatus.changes != 0 {
                post(.event(.portStatusChange, parameter: UInt64(number) << 24, code: .success))
            }
        } else if !state.running, wasRunning {
            state.status |= Status.halted
            state.commandRingRunning = false
            state.started = nil
        }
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

    private var microframeIndex: UInt32 {
        guard let started = state.started else { return 0 }
        let elapsed = ContinuousClock.now - started
        let microseconds = elapsed.components.seconds * 1_000_000 + elapsed.components.attoseconds / 1_000_000_000_000
        return UInt32(truncatingIfNeeded: microseconds / 125) & 0x3FFF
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
        // A USB 2.0 port reset (4.19.5.1) finishes at once: the port is enabled, in U0.
        if value & PortStatus.reset != 0, status & PortStatus.connected != 0 {
            endSuspension(number)
            devices[number - 1].reset()
            status = status & ~PortStatus.linkState | PortStatus.enabled | LinkState.u0 << 5
            notify |= PortStatus.resetChange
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
        guard devices.indices.contains(number - 1) else { return }
        let device = devices[number - 1]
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
        devices[number - 1].setSuspended(false)
        return since
    }

    // Remote wakeup (4.15.2.1): a suspended device with input and DEVICE_REMOTE_WAKEUP set signals resume once the bus
    // has been idle 5 ms by the guest's counter, and its port goes to Resume. Wake enables do not gate it (4.15.2.3).
    private func signalWakeup(_ number: Int) {
        let status = state.ports[number - 1]
        guard status & PortStatus.enabled != 0, status >> 5 & 0xF == LinkState.u3,
            let since = state.suspendedAt[number - 1]
        else { return }
        let device = devices[number - 1]
        guard device.isRemoteWakeupEnabled, device.hasInput else { return }
        let idle = guestClock() - since
        guard idle >= Self.wakeDelay else {
            schedule(.wakeup(port: number), in: Self.wakeDelay - idle)
            return
        }
        state.ports[number - 1] = status & ~PortStatus.linkState | LinkState.resume << 5
        logLink("xHCI port \(number) resumed by its device after \(Self.milliseconds(idle)) ms in U3")
        notifyPort(number, PortStatus.linkChange)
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
        }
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

    private func resetEventRing() {
        var interrupter = state.interrupter
        interrupter.segments = []
        interrupter.backlog = []
        let count = min(Int(interrupter.tableSize), 1 << Self.segmentTableMax)
        for entry in 0..<count {
            let address = interrupter.tableBase + UInt64(entry * 16)
            // A segment outside RAM is refused as one of a bad size is, so every event's address is in RAM.
            guard let base = memory.load(UInt64.self, at: address),
                let size = memory.load(UInt32.self, at: address + 8),
                (16...4096).contains(Int(size & 0xFFFF)),
                memory.host(base & ~0x3F, count: Int(size & 0xFFFF) * 16) != nil
            else {
                interrupter.segments = []
                break
            }
            interrupter.segments.append((base & ~0x3F, Int(size & 0xFFFF)))
        }
        interrupter.segment = 0
        interrupter.index = 0
        interrupter.cycle = true
        state.interrupter = interrupter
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

    // Posts what waited for room, then interrupts again while events stay unread (4.17.2).
    private func flushEvents() {
        while !state.interrupter.backlog.isEmpty, !state.interrupter.isFull {
            let (event, interrupt) = state.interrupter.backlog.removeFirst()
            write(event, interrupt: interrupt)
        }
        let interrupter = state.interrupter
        if !interrupter.segments.isEmpty, interrupter.dequeue & 0b1000 == 0,
            interrupter.enqueue != interrupter.dequeue & ~0xF
        {
            raisePending()
        }
    }

    private func post(_ event: TRB, interrupt: Bool = true) {
        guard !state.interrupter.segments.isEmpty else { return }
        if !state.interrupter.backlog.isEmpty || state.interrupter.isFull {
            if state.interrupter.backlog.count < Self.backlogLimit {
                state.interrupter.backlog.append((event, interrupt))
            }
            return
        }
        write(event, interrupt: interrupt)
    }

    private func write(_ event: TRB, interrupt: Bool) {
        var interrupter = state.interrupter
        memory.write(event, at: interrupter.enqueue, cycle: interrupter.cycle)
        let next = interrupter.next
        if next.segment == 0, next.index == 0 {
            interrupter.cycle.toggle()
        }
        (interrupter.segment, interrupter.index) = next
        state.interrupter = interrupter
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
    // one, so the slot's endpoints run until none has a TD its device takes.
    private func serve(slot id: Int, budget: inout Int) {
        var progressed = true
        while progressed, budget > 0 {
            progressed = false
            for endpoint in (state.slots[id]?.endpoints.keys.sorted() ?? []) where endpoint > 1 {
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
        guard route == 0, port >= 1, port <= devices.count, state.ports[port - 1] & PortStatus.enabled != 0 else {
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
            slot.endpoints[endpoint] = Endpoint(state: .running, ring: ring, interval: Self.interval(of: context))
        }
        let entries = add & 1 != 0 ? slotContext.dword(0) >> 27 : UInt32(slot.endpoints.keys.max() ?? 1)
        setSlotContext(slot, entries: entries, state: slot.endpoints.count > 1 ? 3 : 2)
        state.slots[id] = slot
        return .success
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
        if let td = fetchTD(current.ring, control: endpoint == 1, budget: &budget), let first = td.trbs.first {
            var stopped = first
            var before = 0
            for (address, trb) in td.trbs where trb.kind == .normal {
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
        save(current, id, endpoint)
        return .success
    }

    private func setDequeue(_ id: Int, _ endpoint: Int, _ pointer: UInt64) -> Completion {
        guard let slot = state.slots[id], var current = slot.endpoints[endpoint] else { return .endpointNotEnabled }
        guard current.state == .stopped || current.state == .error else { return .contextStateError }
        current.ring = Ring(dequeue: pointer & ~0xF, cycle: pointer & 1 != 0)
        current.progress = 0
        current.isWaiting = false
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
    }

    // Whether a TD completed or stalled.
    private func transfer(slot id: Int, endpoint number: Int, budget: inout Int) -> Bool {
        guard var slot = state.slots[id], var endpoint = slot.endpoints[number], endpoint.state == .running,
            slot.port >= 1, state.ports[slot.port - 1] & PortStatus.enabled != 0,
            state.ports[slot.port - 1] >> 5 & 0xF == LinkState.u0
        else { return false }
        let device = devices[slot.port - 1]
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
            }
        }
        slot.endpoints[number] = endpoint
        state.slots[id] = slot
        if endpoint.state != .running {
            setEndpointContext(slot, number, state: endpoint.state, ring: endpoint.ring)
        }
        return progressed
    }

    // Nil until software has written the whole TD, or once it has taken all of `budget`, one for each TRB it fetches,
    // Link TRBs among them; a control TD runs from Setup to Status Stage (4.11.2.2).
    private func fetchTD(_ ring: Ring, control: Bool, budget: inout Int) -> (trbs: [(UInt64, TRB)], next: Ring)? {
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
            guard let reply = device.control(setup, data: Data()) else { return .stalled }
            guard let actual = scatter(reply, into: buffers) else { return .completed(.trbError, actual: 0) }
            return .completed(.success, actual: actual)
        }
        // The device takes no more than the wLength its setup names, as QEMU's do, however long the data stage is.
        guard let data = gather(buffers, count: Int(setup.length)) else { return .completed(.trbError, actual: 0) }
        guard device.control(setup, data: data) != nil else { return .stalled }
        return .completed(.success, actual: data.count)
    }

    // A bulk or interrupt TD; odd device context indexes are IN endpoints. An IN TD ends at a short part.
    private func data(_ trbs: [(UInt64, TRB)], _ device: any USBDevice, endpoint: Int, progress: inout Int) -> Outcome {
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
            case .data, .normal:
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
}

// A Transfer Request Block (4.11, 6.4).
struct TRB: Equatable {
    var parameter: UInt64
    var status: UInt32
    var control: UInt32

    enum Kind: UInt32 {
        case normal = 1
        case setup, data, status
        case link = 6
        case eventData
        case enableSlot = 9
        case disableSlot, addressDevice, configureEndpoint, evaluateContext, resetEndpoint
        case stopEndpoint, setDequeue, resetDevice
        case noOp = 23
        case transferEvent = 32
        case commandCompletion, portStatusChange
    }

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
