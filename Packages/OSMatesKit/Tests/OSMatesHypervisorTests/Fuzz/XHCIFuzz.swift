import Foundation
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// The xHCI controller with the machine's USB devices, driven as a guest's driver could: registers, the command ring,
// the device context base array, input and output contexts, transfer rings with Isoch TRBs among them, event ring
// segments, doorbells, the devices' input and the guest's counter. Work the controller schedules, the isochronous
// scheduler's wakes among it, runs on a scripted clock, and the DVD drive's reads end before the next operation, so an
// input runs the same each time. OSMates Audio is on port 9, as in a machine, without a Mac (ADR-0099), and the
// relative mouse on port 10 (ADR-0113). Devices of the Mac's come and go on ports 11 to 26 and answer as the input says:
// at once, later with a wake of their port, with a stall or with the bus's failure (ADR-0192).
enum XHCIFuzz {
    static let ramSize = 0x4_0000
    // Offsets in RAM where a driver keeps its structures.
    static let contexts: UInt64 = 0x0000
    static let commands: UInt64 = 0x1000
    static let events: UInt64 = 0x2000
    static let segmentTable: UInt64 = 0x2800
    static let inputContext: UInt64 = 0x3000
    static let outputs: UInt64 = 0x4000
    static let rings: UInt64 = 0x1_0000
    static let buffers: UInt64 = 0x2_0000
    // A transfer ring holds 63 TRBs and a Link back.
    static let ringLength = 64

    enum Operation: Int, CaseIterable {
        case register, poke, start, command, address, configure, transfer, control, longTD, doorbell, events, clock
        case input, port, fill, plug, unplug, answer
    }

    static let slots = XHCIController.slotCount + 1
    static let macPorts = Array(XHCIController.passthroughPorts) + Array(XHCIController.superSpeedPorts)

    static let registers: [UInt64] = [
        0x00, 0x04, 0x08, 0x10, 0x40, 0x44, 0x54, 0x58, 0x5C, 0x70, 0x74, 0x78, 0x440, 0x450, 0x460, 0x470, 0x1000,
        0x1020, 0x1024, 0x1028, 0x1030, 0x1034, 0x1038, 0x103C, 0x2000, 0x2004, 0x2010, 0x3000, 0x3008, 0x3800,
    ]

    static let target = FuzzTarget(
        name: "xhci", maximumSize: 8192,
        words: FuzzRAM.words(size: ramSize) + [FuzzRAM.base + buffers, FuzzRAM.base + rings, 0x1_0000, 0x1_FFFF],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let machine = Machine()
        defer { machine.stop() }
        while !input.isExhausted {
            machine.step(&input)
        }
    }

    // The guest's counter, and the checks the controller asked for in the order they come due.
    final class ScriptedClock: Sendable {
        let state = Mutex((now: Duration.seconds(1), due: [(at: Duration, work: @Sendable () -> Void)]()))

        var now: Duration { state.withLock { $0.now } }

        func after(_ delay: Duration, _ work: @escaping @Sendable () -> Void) {
            state.withLock { $0.due.append(($0.now + delay, work)) }
        }

        func advance(by step: Duration) {
            state.withLock { $0.now += step }
            for _ in 0..<64 {
                let next = state.withLock { state -> (@Sendable () -> Void)? in
                    guard let index = state.due.indices.min(by: { state.due[$0].at < state.due[$1].at }),
                        state.due[index].at <= state.now
                    else { return nil }
                    return state.due.remove(at: index).work
                }
                guard let next else { return }
                next()
            }
        }
    }

    // A device of the Mac's: each request and transfer takes the next answer the input gave, and waits while there is
    // none, as one the device has not answered yet; an IN one gets at most what it asked for.
    final class Scripted: USBDevice, Sendable {
        let speed: UInt32
        let isRemoteWakeupEnabled: Bool
        private let state = Mutex((answers: [USBTransfer](), wake: (@Sendable () -> Void)?.none))

        init(speed: UInt32, remoteWakeup: Bool) {
            self.speed = speed
            isRemoteWakeupEnabled = remoteWakeup
        }

        var hasInput: Bool {
            state.withLock { !$0.answers.isEmpty }
        }

        func connect(wake: @escaping @Sendable () -> Void) {
            state.withLock { $0.wake = wake }
        }

        func reset() {
            state.withLock { $0.answers = [] }
        }

        func controlTransfer(_ setup: USBSetup, data: Data) -> USBTransfer {
            next(upTo: setup.isIn ? Int(setup.length) : 0)
        }

        func transferIn(endpoint: Int, length: Int) -> USBTransfer {
            next(upTo: length)
        }

        func transferOut(endpoint: Int, data: Data) -> USBTransfer {
            next(upTo: 0)
        }

        func capture() throws -> DeviceState {
            throw HypervisorError.unsupported("saving a device of the Mac's")
        }

        func restore(_ state: DeviceState) throws {}

        func answer(_ transfer: USBTransfer, wake wakes: Bool) {
            let wake = state.withLock { state in
                state.answers.append(transfer)
                return wakes ? state.wake : nil
            }
            wake?()
        }

        private func next(upTo length: Int) -> USBTransfer {
            state.withLock { state in
                guard !state.answers.isEmpty else { return .pending }
                let answer = state.answers.removeFirst()
                guard case .completed(let data) = answer else { return answer }
                return .completed(data.prefix(length))
            }
        }
    }

    final class Machine {
        let ram = FuzzRAM(size: ramSize)
        let clock = ScriptedClock()
        let keyboard = USBHIDDevice(.keyboard, notice: { _ in })
        let tablet = USBHIDDevice(.tablet, notice: { _ in })
        let mouse = USBHIDDevice(.mouse, notice: { _ in })
        let reader = BlockIOThreads(name: "xhci fuzz", count: 1, bufferSize: USBMassStorage.readSize)
        let controller: XHCIController
        // Where the driver enqueues next on each ring, and where it reads the next event.
        var enqueue: [UInt64: (index: Int, cycle: Bool)] = [:]
        var dequeue = (index: 0, cycle: true, size: 16)
        var plugged: [Int: Scripted] = [:]

        init() {
            let drive = OpticalDrive(disc: FuzzDisc.disc(large: true), serial: "0123456789AB")
            let clock = clock
            let sound = MachineSound(
                settings: .standard, host: nil, report: { _ in }, now: { clock.now }, perform: { $0() })
            let devices: [(any USBDevice)?] = [
                keyboard, tablet, USBSerialPort(serial: "0123456789AB"),
                USBMassStorage(drive: drive, serial: "0123456789AB", reader: reader), nil, nil, nil, nil,
                USBAudioDevice(sound: sound), mouse,
            ]
            controller = XHCIController(
                memory: ram.memory, devices: devices, interruptLine: { _ in }, sendMessage: { _, _ in },
                guestClock: { clock.now }, after: { clock.after($0, $1) }, notice: { _ in }, isochronousThread: false)
            controller.writeConfiguration(0b110, at: 0x04, width: 2)
        }

        // The isochronous scheduler's wakes that are due by the scripted clock, as its thread makes them.
        func serviceIsochronous() {
            for _ in 0..<64 {
                guard let next = controller.serviceIsochronous(), next <= clock.now else { return }
            }
        }

        func stop() {
            controller.stop()
        }

        func address(_ offset: UInt64) -> UInt64 { FuzzRAM.base + offset }

        static func ring(slot: Int, endpoint: Int) -> UInt64 {
            rings + UInt64(((slot + 3) % 4 * 8 + (endpoint + 7) % 8) * ringLength * 16)
        }

        func write(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
            controller.writeBAR(0, value, at: offset, width: width)
        }

        func put(_ base: UInt64, parameter: UInt64, status: UInt32, control: UInt32) {
            var (index, cycle) = enqueue[base] ?? (0, true)
            let at = address(base) + UInt64(index * 16)
            ram.memory.store(parameter, at: at)
            ram.memory.store(status, at: at + 8)
            ram.memory.store(control & ~1 | (cycle ? 1 : 0), at: at + 12)
            index += 1
            if index == ringLength - 1 {
                let link = address(base) + UInt64(index * 16)
                ram.memory.store(address(base), at: link)
                ram.memory.store(UInt32(0), at: link + 8)
                ram.memory.store(6 << 10 | 0b10 | (cycle ? 1 : 0), at: link + 12)
                index = 0
                cycle.toggle()
            }
            enqueue[base] = (index, cycle)
        }

        func command(_ kind: UInt32, parameter: UInt64, slot: Int, flags: UInt32) {
            put(commands, parameter: parameter, status: 0, control: kind << 10 | UInt32(slot) << 24 | flags)
            write(0x2000, 0)
        }

        func step(_ input: inout FuzzInput) {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .register:
                let offset =
                    input.flag()
                    ? registers[input.choice(registers.count)] : UInt64(input.integer(UInt16.self) & 0x3FFF)
                let width = [1, 2, 4, 8][input.choice(4)]
                if input.flag() {
                    write(offset, input.integer(UInt64.self), width: width)
                } else {
                    _ = controller.readBAR(0, at: offset, width: width)
                }
            case .poke:
                ram.poke(&input)
            case .start:
                start(&input)
            case .command:
                let kind = UInt32(input.choice(64))
                command(
                    kind, parameter: ram.address(&input), slot: input.choice(XHCIFuzz.slots),
                    flags: UInt32(input.byte()) << 16 | (input.flag() ? 1 << 9 : 0))
            case .address:
                addressDevice(&input)
            case .configure:
                configure(&input)
            case .transfer:
                let (slot, endpoint) = (input.choice(XHCIFuzz.slots), input.choice(32))
                let kind = UInt32([1, 2, 3, 4, 6, 7][input.choice(6)])
                let parameter = kind == 2 ? input.integer(UInt64.self) : ram.address(&input)
                let length = input.flag() ? UInt32(input.integer(UInt16.self)) : input.integer(UInt32.self) & 0x1_FFFF
                let flags = UInt32(input.integer(UInt16.self)) & ~(0x3F << 10) | UInt32(input.byte() & 0b11) << 16
                put(
                    Self.ring(slot: slot, endpoint: endpoint), parameter: parameter, status: length,
                    control: kind << 10 | flags)
                if input.flag() { write(0x2000 + UInt64(slot) * 4, UInt64(endpoint)) }
            case .control:
                controlTransfer(&input)
            case .longTD:
                let (slot, endpoint) = (input.choice(XHCIFuzz.slots), input.choice(32))
                let count = input.choice(48) + 1
                let length = input.integer(UInt32.self) & 0x1_FFFF
                let parameter = ram.address(&input)
                let ring = Self.ring(slot: slot, endpoint: endpoint)
                for index in 0..<count {
                    let last = index == count - 1
                    put(
                        ring, parameter: parameter, status: length, control: 1 << 10 | (last ? 1 << 5 : 1 << 4) | 1 << 2
                    )
                }
                write(0x2000 + UInt64(slot) * 4, UInt64(endpoint))
            case .doorbell:
                write(0x2000 + UInt64(input.choice(XHCIFuzz.slots)) * 4, UInt64(input.integer(UInt32.self)))
            case .events:
                takeEvents()
            case .clock:
                clock.advance(by: .microseconds(Int(input.integer(UInt16.self)) * 16))
                serviceIsochronous()
            case .input:
                let report = Data(input.bytes(upTo: 8))
                (input.flag() ? keyboard : tablet).send(report)
            case .port:
                write(
                    0x440 + UInt64(input.choice(XHCIController.portCount)) * 0x10, UInt64(input.integer(UInt32.self)))
            case .fill:
                // As a guest's loop writes them: the same TRB at each 16 bytes, as far as RAM goes.
                let start = ram.address(&input)
                let count = Int(input.integer(UInt16.self))
                let (parameter, status, control) = (
                    ram.address(&input), input.integer(UInt32.self), input.integer(UInt32.self)
                )
                for index in 0..<count {
                    let (at, wraps) = start.addingReportingOverflow(UInt64(index) * 16)
                    guard !wraps, ram.memory.host(at, count: 16) != nil else { break }
                    ram.memory.store(parameter, at: at)
                    ram.memory.store(status, at: at + 8)
                    ram.memory.store(control, at: at + 12)
                }
            case .plug:
                let speed = [USBSpeed.full, 2, USBSpeed.high, 4][input.choice(4)]
                let device = Scripted(speed: speed, remoteWakeup: input.flag())
                if let port = try? controller.plug(device, superSpeed: speed == 4) {
                    plugged[port] = device
                }
            case .unplug:
                let port = macPorts[input.choice(macPorts.count)]
                if controller.unplug(port: port) != nil {
                    plugged[port] = nil
                }
            case .answer:
                let port = macPorts[input.choice(macPorts.count)]
                let answer: USBTransfer =
                    switch input.choice(5) {
                    case 0: .completed(Data(input.bytes(upTo: 1024)))
                    case 1: .pending
                    case 2: .stalled
                    case 3: .failed(.babble)
                    default: .failed(.transaction)
                    }
                let wakes = input.flag()
                plugged[port]?.answer(answer, wake: wakes)
            }
            // A read of the DVD drive's ends, and with it the port's wake.
            reader.drain()
        }

        // What a driver writes to start the controller (4.2): slots, the context array, the command ring, one event
        // ring segment, the interrupter and Run/Stop.
        func start(_ input: inout FuzzInput) {
            write(0x78, UInt64(input.byte()))
            write(0x70, input.flag() ? address(contexts) : ram.address(&input), width: 8)
            enqueue[commands] = (0, true)
            write(0x58, address(commands) | 1, width: 8)
            let segment = input.flag() ? address(events) : ram.address(&input)
            let size = UInt32(input.integer(UInt16.self))
            dequeue = (0, true, Int(size & 0xFFFF))
            ram.memory.write(Data(count: 16 * 64), at: address(events))
            ram.memory.store(segment, at: address(segmentTable))
            ram.memory.store(size, at: address(segmentTable) + 8)
            write(0x1028, UInt64(input.byte()))
            write(0x1038, segment, width: 8)
            write(0x1030, address(segmentTable), width: 8)
            write(0x1020, 0b10)
            write(0x40, UInt64(input.integer(UInt16.self)))
        }

        // Address Device for the device on a port, after a port reset; the slot's context array entry is its output
        // context or an address of the input's.
        func addressDevice(_ input: inout FuzzInput) {
            let port = input.choice(XHCIController.portCount) + 1
            let slot = input.choice(XHCIFuzz.slots)
            write(0x440 + UInt64(port - 1) * 0x10, 1 << 4 | 1 << 9)
            let output = input.flag() ? address(outputs + UInt64(slot % 16) * 0x400) : ram.address(&input)
            ram.memory.store(output, at: address(contexts) + UInt64(slot) * 8)
            let context = address(inputContext)
            ram.memory.write(Data(count: 0x420), at: context)
            ram.memory.store(UInt32(0b11), at: context + 4)
            ram.memory.store(UInt32(1 << 27 | UInt32(input.byte() & 0xF) << 20), at: context + 0x20)
            ram.memory.store(UInt32(port) << 16, at: context + 0x24)
            ram.memory.store(UInt32(3 << 1 | 4 << 3) | UInt32(input.integer(UInt16.self)) << 16, at: context + 0x44)
            let ring = Self.ring(slot: slot, endpoint: 1)
            enqueue[ring] = (0, true)
            ram.memory.write(Data(count: ringLength * 16), at: address(ring))
            ram.memory.store(address(ring) | 1, at: context + 0x48)
            command(11, parameter: context, slot: slot, flags: input.flag() ? 1 << 9 : 0)
        }

        // Configure Endpoint with the contexts of the endpoints the add flags name, each on its ring.
        func configure(_ input: inout FuzzInput) {
            let slot = input.choice(XHCIFuzz.slots)
            let context = address(inputContext)
            ram.memory.write(Data(count: 0x420), at: context)
            ram.memory.store(input.integer(UInt32.self), at: context)
            let add = input.integer(UInt32.self)
            ram.memory.store(add, at: context + 4)
            ram.memory.store(UInt32(input.byte() & 31) << 27, at: context + 0x20)
            for endpoint in 2...31 where add & 1 << endpoint != 0 {
                let at = context + 0x20 * UInt64(endpoint + 1)
                ram.memory.store(UInt32(input.byte()) << 16, at: at)
                ram.memory.store(
                    UInt32(3 << 1) | UInt32(input.byte() & 7) << 3 | UInt32(input.integer(UInt16.self)) << 16,
                    at: at + 4)
                let ring = Self.ring(slot: slot, endpoint: endpoint)
                enqueue[ring] = (0, true)
                ram.memory.write(Data(count: ringLength * 16), at: address(ring))
                ram.memory.store(address(ring) | 1, at: at + 8)
            }
            command(12, parameter: context, slot: slot, flags: input.flag() ? 1 << 9 : 0)
        }

        // A control transfer on a slot's default endpoint: Setup, a Data stage into the buffers when it has one, then
        // Status (4.11.2.2).
        func controlTransfer(_ input: inout FuzzInput) {
            let slot = input.choice(XHCIFuzz.slots)
            let packet = input.integer(UInt64.self)
            let setup = USBSetup(packet: packet)
            let length = UInt32(setup.length)
            let ring = Self.ring(slot: slot, endpoint: 1)
            let transferType: UInt32 = length == 0 ? 0 : setup.isIn ? 3 : 2
            put(ring, parameter: packet, status: 8, control: 2 << 10 | 1 << 6 | transferType << 16)
            if length > 0 {
                put(
                    ring, parameter: address(buffers), status: length,
                    control: 3 << 10 | 1 << 2 | (setup.isIn ? 1 << 16 : 0))
            }
            put(ring, parameter: 0, status: 0, control: 4 << 10 | 1 << 5 | (setup.isIn && length > 0 ? 0 : 1 << 16))
            write(0x2000 + UInt64(slot) * 4, 1)
        }

        // Reads the events the controller wrote, then moves the dequeue pointer and clears Event Handler Busy.
        func takeEvents() {
            guard (16...4096).contains(dequeue.size) else { return }
            for _ in 0..<dequeue.size {
                let at = address(events) + UInt64(dequeue.index * 16)
                guard let control = ram.memory.load(UInt32.self, at: at + 12), (control & 1 != 0) == dequeue.cycle,
                    dequeue.index < 64
                else { break }
                dequeue.index += 1
                if dequeue.index == dequeue.size {
                    dequeue.index = 0
                    dequeue.cycle.toggle()
                }
            }
            write(0x1038, address(events) + UInt64(dequeue.index * 16) | 0b1000, width: 8)
        }
    }

    // MARK: - Seeds, as XHCITests and a guest's drivers drive the controller

    struct Program {
        var program = FuzzProgram()

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        // 16 slots, the driver's context array, an event ring of 16 at its place, and Run/Stop with interrupts.
        mutating func start() {
            operation(.start)
            program.byte(16)
            program.flag(true)
            program.flag(true)
            program.integer(UInt16(16))
            program.byte(1)
            program.integer(UInt16(0b101))
        }

        mutating func command(_ kind: Int, slot: Int = 0, endpoint: UInt8 = 0, parameter: UInt64? = nil) {
            operation(.command)
            program.choice(kind, of: 64)
            if let parameter {
                program.address(parameter)
            } else {
                program.address(FuzzRAM.base)
            }
            program.choice(slot, of: XHCIFuzz.slots)
            program.byte(endpoint)
            program.flag(false)
        }

        mutating func address(port: Int, slot: Int, speed: UInt8, packetSize: UInt16) {
            operation(.address)
            program.choice(port - 1, of: XHCIController.portCount)
            program.choice(slot, of: XHCIFuzz.slots)
            program.flag(true)
            program.byte(speed)
            program.integer(packetSize)
            program.flag(false)
        }

        // Endpoints by device context index, each with its type, packet size and interval.
        mutating func configure(
            slot: Int, _ endpoints: [(index: Int, type: UInt8, packetSize: UInt16, interval: UInt8)]
        ) {
            operation(.configure)
            program.choice(slot, of: XHCIFuzz.slots)
            program.integer(UInt32(0))
            let add = endpoints.reduce(UInt32(1)) { $0 | 1 << $1.index }
            program.integer(add)
            program.byte(UInt8(endpoints.map(\.index).max() ?? 1))
            for endpoint in endpoints.sorted(by: { $0.index < $1.index }) {
                program.byte(endpoint.interval)
                program.byte(endpoint.type)
                program.integer(endpoint.packetSize)
            }
            program.flag(false)
        }

        mutating func control(slot: Int, _ setup: USBSetup) {
            operation(.control)
            program.choice(slot, of: XHCIFuzz.slots)
            program.integer(
                UInt64(setup.requestType) | UInt64(setup.request) << 8 | UInt64(setup.value) << 16
                    | UInt64(setup.index) << 32 | UInt64(setup.length) << 48)
        }

        // One Normal TRB of `length` bytes from the buffers, with IOC and ISP, and the endpoint's doorbell.
        mutating func transfer(slot: Int, endpoint: Int, length: UInt16, data: [UInt8] = []) {
            if !data.isEmpty {
                operation(.poke)
                program.poke(buffers, data)
            }
            operation(.transfer)
            program.choice(slot, of: XHCIFuzz.slots)
            program.choice(endpoint, of: 32)
            program.choice(0, of: 6)
            program.address(FuzzRAM.base + buffers)
            program.flag(true)
            program.integer(length)
            program.integer(UInt16(1 << 5 | 1 << 2))
            program.byte(0)
            program.flag(true)
        }

        mutating func longTD(slot: Int, endpoint: Int, count: Int, length: UInt32) {
            operation(.longTD)
            program.choice(slot, of: XHCIFuzz.slots)
            program.choice(endpoint, of: 32)
            program.choice(count - 1, of: 48)
            program.integer(length)
            program.address(FuzzRAM.base + buffers)
        }

        mutating func events() {
            operation(.events)
        }

        // Microseconds of the guest's counter since the program began.
        var elapsed = 0

        mutating func clock(microseconds: Int) {
            operation(.clock)
            program.integer(UInt16(microseconds / 16))
            elapsed += microseconds / 16 * 16
        }

        mutating func write(register offset: UInt16, _ value: UInt64) {
            operation(.register)
            program.flag(false)
            program.integer(offset)
            program.choice(2, of: 4)
            program.flag(true)
            program.integer(value)
        }

        mutating func poke(_ offset: UInt64, _ bytes: [UInt8]) {
            operation(.poke)
            program.poke(offset, bytes)
        }

        mutating func doorbell(slot: Int, _ target: UInt32) {
            operation(.doorbell)
            program.choice(slot, of: XHCIFuzz.slots)
            program.integer(target)
        }

        // OSMates Audio on port 9 with an input context of the guest's own: its reset, the slot's output context, then
        // Address Device.
        mutating func addressSound(slot: Int) {
            write(register: 0x4C0, 1 << 4 | 1 << 9)
            events()
            let output = FuzzRAM.base + outputs + UInt64(slot % 16) * 0x400
            poke(contexts + UInt64(slot) * 8, Self.le(output))
            let control = FuzzRAM.base + Machine.ring(slot: slot, endpoint: 1)
            var context = [UInt8](repeating: 0, count: 0x40)
            context.replaceSubrange(4..<8, with: Self.le(UInt32(0b11)))
            context.replaceSubrange(0x20..<0x24, with: Self.le(UInt32(1 << 27 | 3 << 20)))
            context.replaceSubrange(0x24..<0x28, with: Self.le(UInt32(9 << 16)))
            poke(inputContext, context)
            poke(
                inputContext + 0x40, [0, 0, 0, 0] + Self.le(UInt32(3 << 1 | 4 << 3 | 64 << 16)) + Self.le(control | 1))
            command(11, slot: slot, parameter: FuzzRAM.base + inputContext)
            events()
        }

        // Its descriptors, its configuration, the speaker's and then, when asked, the microphone's alternate 1, a
        // clock's frequency, and the three isochronous endpoints each 2^3 microframes.
        mutating func configureSound(slot: Int, microphone: Bool) {
            control(slot: slot, USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18))
            control(slot: slot, USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 226))
            control(slot: slot, USBSetup(requestType: 0x00, request: 0x09, value: 1))
            control(slot: slot, USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 1))
            if microphone {
                control(slot: slot, USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 2))
            }
            control(slot: slot, USBSetup(requestType: 0xA1, request: 0x01, value: 0x0100, index: 0x0100, length: 4))
            configure(slot: slot, [(2, 1, 196, 3), (3, 5, 4, 3), (5, 5, 98, 3)])
            events()
        }

        // `count` Isoch TRBs from the TRB at `index` of an endpoint's ring: SIA, or the frame given, with IOC.
        mutating func isochronous(
            slot: Int, endpoint: Int, at index: Int = 0, count: UInt16 = 1, length: UInt32, buffer: UInt64,
            frame: Int? = nil, chain: Bool = false
        ) {
            let start = frame.map { UInt32($0 & 0x7FF) << 20 } ?? 1 << 31
            fill(
                at: Machine.ring(slot: slot, endpoint: endpoint) + UInt64(index * 16), count: count,
                parameter: FuzzRAM.base + buffer, status: length,
                control: 5 << 10 | 1 << 5 | (chain ? 1 << 4 : 0) | start | 1)
        }

        // The frame of the guest's counter now, as MFINDEX shows it.
        var frame: Int { elapsed / 1000 }

        static func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            withUnsafeBytes(of: value.littleEndian) { Array($0) }
        }

        mutating func input(keyboard: Bool, _ report: [UInt8]) {
            operation(.input)
            program.bytes(report)
            program.flag(keyboard)
        }

        mutating func port(_ number: Int, _ value: UInt32) {
            operation(.port)
            program.choice(number - 1, of: XHCIController.portCount)
            program.integer(value)
        }

        // A device of the Mac's at USB 2.0 port speed ID `speed`, or SuperSpeed's 4, on the first free port of its kind.
        mutating func plug(speed: Int, remoteWakeup: Bool = false) {
            operation(.plug)
            program.choice([1, 2, 3, 4].firstIndex(of: speed) ?? 0, of: 4)
            program.flag(remoteWakeup)
        }

        mutating func unplug(port: Int) {
            operation(.unplug)
            program.choice(XHCIFuzz.macPorts.firstIndex(of: port) ?? 0, of: XHCIFuzz.macPorts.count)
        }

        enum Answer {
            case completed([UInt8])
            case pending, stalled, babble, transaction
        }

        // The next answer of the device on `port`, which wakes the port when `wake` says.
        mutating func answer(port: Int, _ answer: Answer, wake: Bool = true) {
            operation(.answer)
            program.choice(XHCIFuzz.macPorts.firstIndex(of: port) ?? 0, of: XHCIFuzz.macPorts.count)
            switch answer {
            case .completed(let bytes):
                program.choice(0, of: 5)
                program.bytes(bytes)
            case .pending: program.choice(1, of: 5)
            case .stalled: program.choice(2, of: 5)
            case .babble: program.choice(3, of: 5)
            case .transaction: program.choice(4, of: 5)
            }
            program.flag(wake)
        }

        // `count` copies of one TRB from `offset` on.
        mutating func fill(at offset: UInt64, count: UInt16, parameter: UInt64, status: UInt32, control: UInt32) {
            operation(.fill)
            program.address(FuzzRAM.base + offset)
            program.integer(count)
            program.address(parameter)
            program.integer(status)
            program.integer(control)
        }

        // A Bulk-Only command on DCI 4, then its data and status on DCI 3.
        mutating func bulkCommand(slot: Int, _ cdb: [UInt8], expecting length: UInt32, tag: UInt32) {
            var wrapper = Array("USBC".utf8)
            for value in [tag, length] {
                withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
            }
            wrapper += [length == 0 ? 0x00 : 0x80, 0, UInt8(cdb.count)] + cdb
            wrapper += [UInt8](repeating: 0, count: 31 - wrapper.count)
            transfer(slot: slot, endpoint: 4, length: 31, data: wrapper)
        }
    }

    static var seeds: [FuzzSeed] {
        // The keyboard on port 1: its descriptors, a configuration, an interrupt endpoint and a key's reports.
        var keyboard = Program()
        keyboard.start()
        keyboard.events()
        keyboard.port(1, 1 << 4 | 1 << 9)
        keyboard.command(9)
        keyboard.address(port: 1, slot: 1, speed: 1, packetSize: 8)
        keyboard.events()
        keyboard.control(slot: 1, USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18))
        keyboard.control(slot: 1, USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 34))
        keyboard.control(slot: 1, USBSetup(requestType: 0x81, request: 0x06, value: 0x2200, length: 255))
        keyboard.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        keyboard.configure(slot: 1, [(3, 7, 8, 3)])
        keyboard.events()
        keyboard.transfer(slot: 1, endpoint: 3, length: 8)
        keyboard.input(keyboard: true, [0, 0, 0x04, 0, 0, 0, 0, 0])
        keyboard.clock(microseconds: 2000)
        keyboard.transfer(slot: 1, endpoint: 3, length: 8)
        keyboard.input(keyboard: true, [0, 0, 0, 0, 0, 0, 0, 0])
        keyboard.clock(microseconds: 2000)
        keyboard.events()
        // Suspend with remote wakeup, then a key wakes the port.
        keyboard.control(slot: 1, USBSetup(requestType: 0x00, request: 0x03, value: 1))
        keyboard.command(15, slot: 1, endpoint: 3)
        keyboard.port(1, 1 << 16 | 3 << 5 | 1 << 9)
        keyboard.input(keyboard: true, [0, 0, 0x05, 0, 0, 0, 0, 0])
        keyboard.clock(microseconds: 10_000)
        keyboard.port(1, 1 << 16 | 0 << 5 | 1 << 9)
        keyboard.transfer(slot: 1, endpoint: 3, length: 8)
        keyboard.events()

        // The tablet on port 2, and the commands a driver sends an endpoint and a slot.
        var tablet = Program()
        tablet.start()
        tablet.port(2, 1 << 4 | 1 << 9)
        tablet.command(9)
        tablet.address(port: 2, slot: 1, speed: 1, packetSize: 8)
        tablet.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        tablet.configure(slot: 1, [(3, 7, 8, 3)])
        tablet.transfer(slot: 1, endpoint: 3, length: 8)
        tablet.input(keyboard: false, [1, 0, 0xEB, 0x3F, 0x1B, 0x00, 0, 0])
        tablet.events()
        tablet.command(15, slot: 1, endpoint: 3)
        tablet.command(16, slot: 1, endpoint: 3, parameter: FuzzRAM.base + Machine.ring(slot: 1, endpoint: 3) | 1)
        tablet.command(13, slot: 1, endpoint: 0, parameter: FuzzRAM.base + inputContext)
        tablet.command(23)
        tablet.command(17, slot: 1)
        tablet.command(10, slot: 1)
        tablet.events()

        // The DVD drive on port 4: a configuration, two TEST UNIT READYs, an INQUIRY and a READ(10) of 1.5 MiB that
        // moves in two parts, into TRBs of 96 KiB, one of which holds the parts' border.
        var drive = Program()
        drive.start()
        drive.port(4, 1 << 4 | 1 << 9)
        drive.command(9)
        drive.address(port: 4, slot: 1, speed: 3, packetSize: 64)
        drive.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        drive.configure(slot: 1, [(3, 6, 512, 0), (4, 2, 512, 0)])
        drive.events()
        for tag in UInt32(1)...2 {
            drive.bulkCommand(slot: 1, [0, 0, 0, 0, 0, 0], expecting: 0, tag: tag)
            drive.transfer(slot: 1, endpoint: 3, length: 13)
            drive.events()
        }
        drive.bulkCommand(slot: 1, [0x12, 0, 0, 0, 36, 0], expecting: 36, tag: 3)
        drive.transfer(slot: 1, endpoint: 3, length: 36)
        drive.transfer(slot: 1, endpoint: 3, length: 13)
        drive.events()
        drive.bulkCommand(slot: 1, [0x28, 0, 0, 0, 0, 0, 0, 0x03, 0, 0], expecting: 3 << 19, tag: 4)
        drive.longTD(slot: 1, endpoint: 3, count: 16, length: 0x1_8000)
        drive.events()
        drive.transfer(slot: 1, endpoint: 3, length: 13)
        drive.events()

        // The serial port on port 3: its line, DTR, and bytes out.
        var serial = Program()
        serial.start()
        serial.port(3, 1 << 4 | 1 << 9)
        serial.command(9)
        serial.address(port: 3, slot: 1, speed: 3, packetSize: 64)
        serial.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        serial.configure(slot: 1, [(3, 6, 512, 0), (4, 2, 512, 0), (7, 7, 16, 9)])
        serial.control(slot: 1, USBSetup(requestType: 0xA1, request: 0x21, length: 7))
        serial.control(slot: 1, USBSetup(requestType: 0x21, request: 0x22, value: 1))
        serial.transfer(slot: 1, endpoint: 7, length: 16)
        serial.transfer(slot: 1, endpoint: 4, length: 9, data: Array("{\"id\":1}\n".utf8))
        serial.transfer(slot: 1, endpoint: 3, length: 512)
        serial.events()

        // A TD of 4,096 chained Normal TRBs and a Link back to its first without a toggle: it never ends, and a doorbell
        // fetches 2^16 TRBs of it at most.
        var loop = Program()
        loop.start()
        loop.port(4, 1 << 4 | 1 << 9)
        loop.command(9)
        loop.address(port: 4, slot: 1, speed: 3, packetSize: 64)
        loop.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        loop.configure(slot: 1, [(4, 2, 512, 0)])
        loop.fill(at: buffers, count: 4096, parameter: FuzzRAM.base + rings, status: 8, control: 1 << 10 | 1 << 4 | 1)
        loop.fill(at: buffers + 0x1_0000, count: 1, parameter: FuzzRAM.base + buffers, status: 0, control: 6 << 10 | 1)
        loop.command(15, slot: 1, endpoint: 4)
        loop.command(16, slot: 1, endpoint: 4, parameter: FuzzRAM.base + buffers | 1)
        loop.operation(.doorbell)
        loop.program.choice(1, of: XHCIFuzz.slots)
        loop.program.integer(UInt32(4))
        loop.events()

        // OSMates Audio on port 9 as Windows streams it: SIA TDs on the speaker, its feedback and the microphone, a
        // Frame ID TD in the window, one outside it that gets Missed Service, and the scheduler's wakes in between.
        var streams = Program()
        streams.start()
        streams.events()
        streams.command(9)
        streams.addressSound(slot: 1)
        streams.configureSound(slot: 1, microphone: true)
        streams.isochronous(slot: 1, endpoint: 2, count: 16, length: 196, buffer: buffers)
        streams.isochronous(slot: 1, endpoint: 3, count: 16, length: 4, buffer: buffers + 0x1000)
        streams.isochronous(slot: 1, endpoint: 5, count: 16, length: 98, buffer: buffers + 0x2000)
        for endpoint: UInt32 in [2, 3, 5] {
            streams.doorbell(slot: 1, endpoint)
        }
        for _ in 0..<4 {
            streams.clock(microseconds: 1008)
            streams.events()
        }
        streams.isochronous(slot: 1, endpoint: 2, at: 16, length: 196, buffer: buffers, frame: streams.frame + 20)
        streams.isochronous(slot: 1, endpoint: 2, at: 17, length: 196, buffer: buffers, frame: streams.frame + 1000)
        streams.doorbell(slot: 1, 2)
        for _ in 0..<3 {
            streams.clock(microseconds: 8000)
            streams.events()
        }

        // The bounds: nine TRBs in a TD and a TD past its packet end with TRB Error, the microphone's endpoint at
        // alternate 0 takes no TD, Stop Endpoint before a TD's time, another alternate after the doorbell, and a second
        // Address Device that moves the port to a newer slot.
        var bounds = Program()
        bounds.start()
        bounds.events()
        bounds.command(9)
        bounds.addressSound(slot: 1)
        bounds.configureSound(slot: 1, microphone: false)
        bounds.isochronous(slot: 1, endpoint: 2, count: 9, length: 16, buffer: buffers, chain: true)
        bounds.doorbell(slot: 1, 2)
        bounds.events()
        let ring = FuzzRAM.base + Machine.ring(slot: 1, endpoint: 2)
        bounds.command(16, slot: 1, endpoint: 2, parameter: ring + 9 * 16 | 1)
        bounds.isochronous(slot: 1, endpoint: 2, at: 9, length: 1000, buffer: buffers)
        bounds.doorbell(slot: 1, 2)
        bounds.isochronous(slot: 1, endpoint: 5, count: 2, length: 98, buffer: buffers + 0x2000)
        bounds.doorbell(slot: 1, 5)
        bounds.events()
        bounds.command(16, slot: 1, endpoint: 2, parameter: ring + 10 * 16 | 1)
        bounds.isochronous(slot: 1, endpoint: 2, at: 10, count: 4, length: 196, buffer: buffers)
        bounds.doorbell(slot: 1, 2)
        bounds.command(15, slot: 1, endpoint: 2)
        bounds.clock(microseconds: 5008)
        bounds.events()
        bounds.isochronous(slot: 1, endpoint: 3, count: 4, length: 4, buffer: buffers + 0x1000)
        bounds.doorbell(slot: 1, 3)
        bounds.control(slot: 1, USBSetup(requestType: 0x01, request: 0x0B, value: 0, index: 1))
        bounds.clock(microseconds: 10_000)
        bounds.events()
        bounds.command(9)
        bounds.addressSound(slot: 2)
        bounds.doorbell(slot: 1, 2)
        bounds.clock(microseconds: 5008)
        bounds.events()

        // A device of the Mac's on port 11: the guest's reset and enumeration, with a request that waits for the device's
        // wake, a TD the bus fails, which halts its endpoint, Reset Endpoint, and an unplug with a TD under way. Then a
        // SuperSpeed one on port 19: a warm reset, a request it stalls, and a wake from U3.
        var hotPlug = Program()
        hotPlug.start()
        hotPlug.events()
        hotPlug.plug(speed: 3)
        hotPlug.events()
        hotPlug.port(11, 1 << 17 | 1 << 9)
        hotPlug.command(9)
        hotPlug.address(port: 11, slot: 1, speed: 3, packetSize: 64)
        hotPlug.events()
        hotPlug.control(slot: 1, USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18))
        let descriptor = FakeUSBHostDevices.device(vendor: 0x0781, product: 0x5581, usb: 0x0200, packetSize: 64)
        hotPlug.answer(port: 11, .completed([UInt8](descriptor)))
        hotPlug.events()
        hotPlug.control(slot: 1, USBSetup(requestType: 0x00, request: 0x09, value: 1))
        hotPlug.answer(port: 11, .completed([]))
        hotPlug.configure(slot: 1, [(3, 6, 512, 0), (4, 2, 512, 0)])
        hotPlug.events()
        hotPlug.transfer(slot: 1, endpoint: 3, length: 512)
        hotPlug.answer(port: 11, .transaction)
        hotPlug.events()
        hotPlug.command(14, slot: 1, endpoint: 3)
        hotPlug.answer(port: 11, .completed([]), wake: false)
        hotPlug.transfer(slot: 1, endpoint: 4, length: 31, data: [UInt8](repeating: 0x55, count: 31))
        hotPlug.transfer(slot: 1, endpoint: 3, length: 512)
        hotPlug.answer(port: 11, .babble)
        hotPlug.events()
        hotPlug.command(14, slot: 1, endpoint: 3)
        hotPlug.transfer(slot: 1, endpoint: 3, length: 512)
        hotPlug.unplug(port: 11)
        hotPlug.events()
        hotPlug.command(15, slot: 1, endpoint: 3)
        hotPlug.command(10, slot: 1)
        hotPlug.events()
        hotPlug.plug(speed: 4, remoteWakeup: true)
        hotPlug.events()
        hotPlug.port(19, 1 << 31 | 1 << 17 | 1 << 9)
        hotPlug.events()
        hotPlug.command(9)
        hotPlug.address(port: 19, slot: 2, speed: 4, packetSize: 512)
        hotPlug.control(slot: 2, USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 9))
        hotPlug.answer(port: 19, .stalled)
        hotPlug.events()
        hotPlug.port(19, 1 << 16 | 3 << 5 | 1 << 9)
        hotPlug.answer(port: 19, .completed([1, 2, 3]))
        hotPlug.clock(microseconds: 10_000)
        hotPlug.events()

        return [
            FuzzSeed("keyboard", keyboard.program.bytes), FuzzSeed("tablet-commands", tablet.program.bytes),
            FuzzSeed("dvd-drive", drive.program.bytes), FuzzSeed("serial-port", serial.program.bytes),
            FuzzSeed("looping-td", loop.program.bytes), FuzzSeed("audio-streams", streams.program.bytes),
            FuzzSeed("audio-bounds", bounds.program.bytes), FuzzSeed("hot-plug", hotPlug.program.bytes),
        ]
    }
}
