import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the controller as a driver does, with its rings and contexts in a block of host memory posing as guest RAM.
@Suite struct XHCITests {
    let memory: GuestMemory
    let input = USBInput()
    let loopback = Loopback()
    let controller: XHCIController
    let line = Line()
    static let base: UInt64 = 0x4000_0000
    static let contexts = base + 0x1000
    static let commands = base + 0x2000
    static let events = base + 0x3000
    static let segmentTable = base + 0x3800
    static let output = base + 0x4000
    static let inputContext = base + 0x5000
    static let control = base + 0x6000
    static let interrupt = base + 0x7000
    static let bulkOut = base + 0x8000
    static let bulkIn = base + 0x9000
    static let buffer = base + 0x10000

    final class Line: Sendable {
        let level = Mutex(false)
    }

    // A high-speed device that sends back on its bulk IN endpoint what its bulk OUT endpoint took.
    final class Loopback: USBDevice, Sendable {
        let speed = USBSpeed.high
        let held = Mutex(Data())
        let stalls = Mutex(false)
        let wake = Mutex<(@Sendable () -> Void)?>(nil)

        func connect(wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = wake }
        }

        func reset() {
            held.withLock { $0 = Data() }
        }

        func control(_ setup: USBSetup, data: Data) -> Data? {
            Data()
        }

        func transferIn(endpoint: Int, length: Int) -> USBTransfer {
            if stalls.withLock({ $0 }) { return .stalled }
            return held.withLock { held in
                guard !held.isEmpty else { return .pending }
                let part = Data(held.prefix(length))
                held = Data(held.dropFirst(length))
                return .completed(part)
            }
        }

        func transferOut(endpoint: Int, data: Data) -> USBTransfer {
            held.withLock { $0.append(data) }
            return .completed(Data())
        }
    }

    // Producer rings of 16 TRBs whose last is a Link TRB back to the start; the event ring has 16 TRBs too.
    final class Ring {
        let base: UInt64
        var index = 0
        var cycle = true

        init(base: UInt64) {
            self.base = base
        }
    }

    let commandRing = Ring(base: Self.commands)
    let controlRing = Ring(base: Self.control)
    let interruptRing = Ring(base: Self.interrupt)
    let bulkOutRing = Ring(base: Self.bulkOut)
    let bulkInRing = Ring(base: Self.bulkIn)
    let eventRing = Ring(base: Self.events)

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: Self.base, size: 1 << 20, pointer: pointer)
        let line = line
        controller = XHCIController(
            memory: memory, devices: [input.keyboard, input.tablet, loopback],
            interruptLine: { level in line.level.withLock { $0 = level } }, sendMessage: { _, _ in })
        controller.writeConfiguration(0b110, at: 0x04, width: 2)
    }

    // MARK: - Driver

    func register(_ offset: UInt64) -> UInt64 {
        controller.readBAR(0, at: offset, width: 4)
    }

    func set(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        controller.writeBAR(0, value, at: offset, width: width)
    }

    func start() {
        set(0x40 + 0x38, 16)
        set(0x40 + 0x30, Self.contexts, width: 8)
        set(0x40 + 0x18, Self.commands | 1, width: 8)
        memory.store(Self.events, at: Self.segmentTable)
        memory.store(UInt32(16), at: Self.segmentTable + 8)
        set(0x1028, 1)
        set(0x1038, Self.events, width: 8)
        set(0x1030, Self.segmentTable, width: 8)
        set(0x1020, 0b10)
        set(0x40, 0b101)
    }

    func enqueue(_ ring: Ring, _ parameter: UInt64, status: UInt32 = 0, control: UInt32) {
        let address = ring.base + UInt64(ring.index * 16)
        memory.store(parameter, at: address)
        memory.store(status, at: address + 8)
        memory.store(control | (ring.cycle ? 1 : 0), at: address + 12)
        ring.index += 1
        if ring.index == 15 {
            let link = ring.base + 15 * 16
            memory.store(ring.base, at: link)
            memory.store(UInt32(0), at: link + 8)
            memory.store(6 << 10 | 0b10 | (ring.cycle ? 1 : 0), at: link + 12)
            ring.index = 0
            ring.cycle.toggle()
        }
    }

    // The next event, which the driver then acknowledges by moving the dequeue pointer and clearing EHB.
    func nextEvent() -> TRB? {
        let address = eventRing.base + UInt64(eventRing.index * 16)
        guard let control = memory.load(UInt32.self, at: address + 12), (control & 1 != 0) == eventRing.cycle,
            let parameter = memory.load(UInt64.self, at: address),
            let status = memory.load(UInt32.self, at: address + 8)
        else { return nil }
        eventRing.index += 1
        if eventRing.index == 16 {
            eventRing.index = 0
            eventRing.cycle.toggle()
        }
        set(0x1038, eventRing.base + UInt64(eventRing.index * 16) | 0b1000, width: 8)
        return TRB(parameter: parameter, status: status, control: control)
    }

    func command(_ kind: UInt32, parameter: UInt64 = 0, slot: UInt32 = 0, flags: UInt32 = 0) -> TRB? {
        enqueue(commandRing, parameter, control: kind << 10 | slot << 24 | flags)
        set(0x2000, 0)
        return nextEvent()
    }

    func controlTransfer(_ setup: USBSetup, length: Int, ioc: Bool = true) {
        let packet =
            UInt64(setup.requestType) | UInt64(setup.request) << 8 | UInt64(setup.value) << 16
            | UInt64(setup.index) << 32 | UInt64(setup.length) << 48
        let transferType: UInt32 = length == 0 ? 0 : setup.isIn ? 3 : 2
        enqueue(controlRing, packet, status: 8, control: 2 << 10 | 1 << 6 | transferType << 16)
        if length > 0 {
            enqueue(
                controlRing, Self.buffer, status: UInt32(length),
                control: 3 << 10 | 1 << 2 | (setup.isIn ? 1 << 16 : 0))
        }
        enqueue(controlRing, 0, control: 4 << 10 | (ioc ? 1 << 5 : 0) | (setup.isIn && length > 0 ? 0 : 1 << 16))
        set(0x2000 + 4, 1)
    }

    func addressKeyboard() throws -> UInt32 {
        try address(port: 1, speed: 1, packetSize: 8)
    }

    func address(port: UInt32, speed: UInt32, packetSize: UInt32) throws -> UInt32 {
        let enabled = try #require(command(9))
        #expect(enabled.status >> 24 == 1)
        let slot = enabled.control >> 24
        memory.store(Self.output, at: Self.contexts + UInt64(slot) * 8)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b11), at: Self.inputContext + 4)
        // Slot context: one context entry, the speed and the root hub port.
        memory.store(UInt32(1 << 27 | speed << 20), at: Self.inputContext + 0x20)
        memory.store(UInt32(port << 16), at: Self.inputContext + 0x24)
        // Control endpoint: 3 errors, control type, the packet size, the ring with cycle 1.
        memory.store(UInt32(3 << 1 | 4 << 3 | packetSize << 16), at: Self.inputContext + 0x40 + 4)
        memory.store(Self.control | 1, at: Self.inputContext + 0x40 + 8)
        set(0x440 + UInt64(port - 1) * 0x10, 1 << 4 | 1 << 9)
        #expect(nextEvent()?.parameter == UInt64(port) << 24)
        let addressed = try #require(command(11, parameter: Self.inputContext, slot: slot))
        #expect(addressed.status >> 24 == 1)
        return slot
    }

    // The loopback device on port 3, with endpoint 2 OUT at DCI 4 and endpoint 1 IN at DCI 3.
    func configureLoopback() throws -> UInt32 {
        let slot = try address(port: 3, speed: 3, packetSize: 64)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b11001), at: Self.inputContext + 4)
        memory.store(UInt32(4 << 27 | 3 << 20), at: Self.inputContext + 0x20)
        for (index, type, ring) in [(3, UInt32(6), Self.bulkIn), (4, UInt32(2), Self.bulkOut)] {
            let endpoint = Self.inputContext + 0x20 * UInt64(index + 1)
            memory.store(UInt32(3 << 1 | type << 3 | 512 << 16), at: endpoint + 4)
            memory.store(ring | 1, at: endpoint + 8)
        }
        let configured = try #require(command(12, parameter: Self.inputContext, slot: slot))
        #expect(configured.status >> 24 == 1)
        return slot
    }

    func configureKeyboard(_ slot: UInt32) throws {
        controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(nextEvent()?.status == 1 << 24)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b1001), at: Self.inputContext + 4)
        memory.store(UInt32(3 << 27 | 1 << 20), at: Self.inputContext + 0x20)
        // DCI 3, endpoint 1 IN: interrupt IN type, 8-byte packets.
        let endpoint = Self.inputContext + 0x20 * 4
        memory.store(UInt32(3 << 1 | 7 << 3 | 8 << 16), at: endpoint + 4)
        memory.store(Self.interrupt | 1, at: endpoint + 8)
        let configured = try #require(command(12, parameter: Self.inputContext, slot: slot))
        #expect(configured.status >> 24 == 1)
    }

    // MARK: - Tests

    @Test func describesItselfAndItsPorts() {
        #expect(controller.readBAR(0, at: 0, width: 1) == 0x40)
        #expect(controller.readBAR(0, at: 2, width: 2) == 0x0100)
        #expect(register(0x04) >> 24 == 8)
        // The Supported Protocol capability names USB 2.0 for ports 1 to 8.
        #expect(register(0x20) == 0x0200_0002)
        #expect(register(0x28) == 0x0801)

        let keyboard = register(0x440)
        #expect(keyboard & 1 == 1, "connected")
        #expect(keyboard & 1 << 17 != 0, "connect change")
        #expect(keyboard >> 10 & 0xF == 1, "full speed")
        #expect(register(0x460) >> 10 & 0xF == 3, "high speed")
        #expect(register(0x470) & 1 == 0, "nothing on port 4")
        #expect(register(0x44) & 1 == 1, "halted until started")
    }

    @Test func resetsAPortAndInterrupts() {
        start()
        #expect(register(0x44) & 1 == 0)
        set(0x440, 1 << 4 | 1 << 9)
        let port = register(0x440)
        #expect(port & 0b10 != 0, "enabled")
        #expect(port & 1 << 21 != 0, "reset change")
        #expect(port >> 5 & 0xF == 0, "U0")
        #expect(line.level.withLock { $0 })
        #expect(register(0x1020) & 1 == 1)

        let event = nextEvent()
        #expect(event?.kind == .portStatusChange)
        #expect(event.map { $0.parameter >> 24 } == 1)
        set(0x1020, 0b11)
        #expect(!line.level.withLock { $0 })

        set(0x440, 1 << 17 | 1 << 21 | 1 << 9)
        #expect(register(0x440) & (1 << 17 | 1 << 21) == 0)
    }

    @Test func enumeratesTheKeyboardAndDeliversItsReports() async throws {
        start()
        let slot = try addressKeyboard()
        #expect(memory.load(UInt32.self, at: Self.output + 12).map { $0 >> 27 } == 2, "addressed")

        controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18), length: 18)
        let descriptor = try #require(memory.read(Self.buffer, count: 18))
        #expect(descriptor[0] == 18)
        #expect(descriptor[8] == 0x09 && descriptor[9] == 0x12, "vendor 0x1209")
        let completed = try #require(nextEvent())
        #expect(completed.kind == .transferEvent)
        #expect(completed.status == 1 << 24)
        #expect(completed.control >> 24 == slot)
        #expect(completed.control >> 16 & 0x1F == 1)

        try configureKeyboard(slot)
        #expect(memory.load(UInt32.self, at: Self.output + 12).map { $0 >> 27 } == 3, "configured")

        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + 4, 3)
        #expect(nextEvent() == nil, "nothing to report yet")

        try await input.perform(.press(Keystroke(.a, modifiers: [.shift])), width: 800, height: 600)
        let report = try #require(nextEvent())
        #expect(report.status == 1 << 24)
        #expect(report.parameter == Self.interrupt)
        #expect(memory.read(Self.buffer + 0x100, count: 8) == Data([0x02, 0, 0, 0, 0, 0, 0, 0]))

        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + 4, 3)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(memory.read(Self.buffer + 0x100, count: 8) == Data([0x02, 0, 0x04, 0, 0, 0, 0, 0]))
    }

    // Windows cancels a transfer by stopping its endpoint, and waits two seconds for the TD's Stopped event.
    @Test func reportsATDLeftOnTheRingWhenItsEndpointStops() async throws {
        start()
        let slot = try addressKeyboard()
        try configureKeyboard(slot)

        // Nothing on the ring: a Force Stopped Event at the dequeue pointer.
        let idle = try #require(command(15, slot: slot, flags: 3 << 16))
        #expect(idle.kind == .transferEvent && idle.status == 27 << 24)
        #expect(idle.parameter == Self.interrupt)
        #expect(idle.control >> 24 == slot && idle.control >> 16 & 0x1F == 3)
        let stopped = try #require(nextEvent())
        #expect(stopped.kind == .commandCompletion && stopped.status >> 24 == 1)

        // A TD the keyboard has no report for yet stops with all of its 8 bytes left.
        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        #expect(nextEvent() == nil)
        let waiting = try #require(command(15, slot: slot, flags: 3 << 16))
        #expect(waiting.kind == .transferEvent)
        #expect(waiting.status == 26 << 24 | 8)
        #expect(waiting.parameter == Self.interrupt)
        #expect(waiting.control >> 24 == slot && waiting.control >> 16 & 0x1F == 3)
        #expect(nextEvent()?.kind == .commandCompletion)

        // The driver moves past it; a TD it then writes without ringing has not started.
        let moved = try #require(command(16, parameter: (Self.interrupt + 16) | 1, slot: slot, flags: 3 << 16))
        #expect(moved.status >> 24 == 1)
        set(0x2000 + UInt64(slot) * 4, 3)
        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        let unstarted = try #require(command(15, slot: slot, flags: 3 << 16))
        #expect(unstarted.status >> 24 == 27)
        #expect(unstarted.parameter == Self.interrupt + 16)
        #expect(nextEvent()?.kind == .commandCompletion)

        // Rung again, the endpoint goes on with the TD.
        set(0x2000 + UInt64(slot) * 4, 3)
        try await input.perform(.keyDown(.a), width: 800, height: 600)
        #expect(nextEvent()?.status == 1 << 24)
    }

    @Test func reportsAShortPacketThenTheStatusStage() throws {
        start()
        _ = try addressKeyboard()
        controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 64), length: 64)
        let short = try #require(nextEvent())
        #expect(short.status >> 24 == 13)
        #expect(short.status & 0xFF_FFFF == 64 - 18)
        #expect(nextEvent()?.status == 1 << 24)
    }

    // Windows chains an Event Data TRB to the Data Stage and another to the Status Stage.
    @Test func runsAControlTransferWithEventDataTRBs() throws {
        start()
        _ = try addressKeyboard()
        let packet: UInt64 = 0x80 | 0x06 << 8 | 0x0100 << 16 | 64 << 48
        enqueue(controlRing, packet, status: 8, control: 2 << 10 | 1 << 6 | 3 << 16)
        enqueue(controlRing, Self.buffer, status: 64, control: 3 << 10 | 1 << 16 | 1 << 4)
        enqueue(controlRing, 0xAAAA, control: 7 << 10 | 1 << 5)
        enqueue(controlRing, 0, control: 4 << 10 | 1 << 4)
        enqueue(controlRing, 0xBBBB, control: 7 << 10 | 1 << 5)
        set(0x2000 + 4, 1)

        let data = try #require(nextEvent())
        #expect(data.parameter == 0xAAAA)
        #expect(data.control & 1 << 2 != 0, "an Event Data event")
        #expect(data.status == 13 << 24 | 18, "a short packet of 18 bytes")
        let status = try #require(nextEvent())
        #expect(status.parameter == 0xBBBB)
        #expect(status.status == 1 << 24)
    }

    @Test func stallsAnUnknownRequestAndRecoversTheEndpoint() throws {
        start()
        let slot = try addressKeyboard()
        controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0700, length: 8), length: 8)
        let stalled = try #require(nextEvent())
        #expect(stalled.status >> 24 == 6)
        #expect(memory.load(UInt32.self, at: Self.output + 0x20).map { $0 & 0b111 } == 2, "halted")

        #expect(command(14, slot: slot, flags: 1 << 16)?.status == 1 << 24)
        let next = Self.control + UInt64(controlRing.index * 16)
        #expect(
            command(16, parameter: next | (controlRing.cycle ? 1 : 0), slot: slot, flags: 1 << 16)?.status == 1 << 24)
        #expect(memory.load(UInt32.self, at: Self.output + 0x20).map { $0 & 0b111 } == 3, "stopped")

        controlTransfer(USBSetup(requestType: 0x80, request: 0x08, length: 1), length: 1)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(memory.load(UInt32.self, at: Self.output + 0x20).map { $0 & 0b111 } == 1, "running again")
    }

    @Test func movesBulkDataOutAndBackIn() throws {
        start()
        let slot = try configureLoopback()
        let sent = Data((0..<1500).map { UInt8(truncatingIfNeeded: $0) })
        memory.write(sent, at: Self.buffer)
        // One TD of two chained TRBs, split where the bytes need not line up with packets.
        enqueue(bulkOutRing, Self.buffer, status: 1000, control: 1 << 10 | 1 << 4)
        enqueue(bulkOutRing, Self.buffer + 1000, status: 500, control: 1 << 10 | 1 << 5)
        set(0x2000 + UInt64(slot) * 4, 4)
        let out = try #require(nextEvent())
        #expect(out.status == 1 << 24)
        #expect(out.parameter == Self.bulkOut + 16)
        #expect(out.control >> 16 & 0x1F == 4)
        #expect(loopback.held.withLock { $0 } == sent)

        enqueue(bulkInRing, Self.buffer + 0x1000, status: 700, control: 1 << 10 | 1 << 4 | 1 << 2)
        enqueue(bulkInRing, Self.buffer + 0x1000 + 700, status: 800, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(memory.read(Self.buffer + 0x1000, count: 1500) == sent)
    }

    @Test func endsABulkINTransferAtAShortPacketAndWaitsWithoutData() throws {
        start()
        let slot = try configureLoopback()
        enqueue(bulkInRing, Self.buffer, status: 512, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        #expect(nextEvent() == nil, "the device has nothing yet")

        // The OUT transfer readies the IN endpoint, whose TD then completes without another doorbell.
        memory.write(Data(repeating: 0x5A, count: 100), at: Self.buffer + 0x1000)
        enqueue(bulkOutRing, Self.buffer + 0x1000, status: 100, control: 1 << 10 | 1 << 5)
        set(0x2000 + UInt64(slot) * 4, 4)
        #expect(nextEvent().map { $0.control >> 16 & 0x1F } == 4)
        let short = try #require(nextEvent())
        #expect(short.status == 13 << 24 | (512 - 100), "a short packet with 412 bytes left")
        #expect(short.control >> 16 & 0x1F == 3)
        #expect(memory.read(Self.buffer, count: 100) == Data(repeating: 0x5A, count: 100))
    }

    @Test func haltsABulkEndpointThatStallsAndRunsItAgain() throws {
        start()
        let slot = try configureLoopback()
        loopback.stalls.withLock { $0 = true }
        enqueue(bulkInRing, Self.buffer, status: 13, control: 1 << 10 | 1 << 5)
        set(0x2000 + UInt64(slot) * 4, 3)
        #expect(nextEvent().map { $0.status >> 24 } == 6)
        #expect(memory.load(UInt32.self, at: Self.output + 0x20 * 3).map { $0 & 0b111 } == 2, "halted")

        loopback.stalls.withLock { $0 = false }
        loopback.held.withLock { $0 = Data([1, 2, 3]) }
        #expect(command(14, slot: slot, flags: 3 << 16)?.status == 1 << 24)
        #expect(command(16, parameter: Self.bulkIn | 1, slot: slot, flags: 3 << 16)?.status == 1 << 24)
        set(0x2000 + UInt64(slot) * 4, 3)
        let again = try #require(nextEvent())
        #expect(again.status == 13 << 24 | 10)
        #expect(memory.read(Self.buffer, count: 3) == Data([1, 2, 3]))
    }

    @Test func holdsEventsWhileTheRingIsFull() throws {
        start()
        // 20 completions without the driver reading any: the ring holds 15, the controller keeps the rest.
        for count in [12, 8] {
            for _ in 0..<count {
                enqueue(commandRing, 0, control: 23 << 10)
            }
            set(0x2000, 0)
        }
        var seen = 0
        while nextEvent() != nil {
            seen += 1
        }
        #expect(seen == 20)
    }

    @Test func stopsTheCommandRingWhenAsked() {
        start()
        #expect(command(23)?.status == 1 << 24)
        #expect(register(0x58) & 1 << 3 != 0, "running")
        set(0x58, 1 << 1)
        let stopped = nextEvent()
        #expect(stopped.map { $0.status >> 24 } == 24)
        #expect(register(0x58) & 1 << 3 == 0)
    }

    @Test func turnsActionsIntoReports() async throws {
        #expect(
            USBInput.tabletReport(DisplayPoint(x: 399, y: 0), width: 800, height: 600, buttons: 1)
                == Data([1, 0xEB, 0x3F, 0x1B, 0x00, 0, 0]))
        await #expect(throws: InputError.self) {
            try await input.perform(.move(to: DisplayPoint(x: 800, y: 0)), width: 800, height: 600)
        }
    }
}
