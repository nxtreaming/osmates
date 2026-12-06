import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the controller as a driver does, with its rings and contexts in a block of host memory posing as guest RAM.
@Suite struct XHCITests {
    let memory: GuestMemory
    let input: USBInput
    let loopback = Loopback()
    let isochronous = Isochronous()
    let controller: XHCIController
    let line = Line()
    let clock = TestClock()
    let checks = Checks()
    let notices = Notices()
    let powerEvents = PowerEvents()
    let messages = Messages()
    // The ports with a device, from 1.
    let connected: [UInt64]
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
    // Isochronous rings, up to 4096 TRBs each, and their packets' buffers.
    static let isochronousOut = base + 0x20000
    static let isochronousIn = base + 0x30000
    static let isochronousFeedback = base + 0x40000
    static let packets = base + 0x50000

    final class Line: Sendable {
        let level = Mutex(false)
    }

    // The guest's counter, which only the test moves.
    final class TestClock: Sendable {
        let now = Mutex(Duration.seconds(100))
    }

    final class Notices: Sendable {
        let lines = Mutex<[String]>([])
    }

    // The PM_PME messages the controller sent.
    final class PowerEvents: Sendable {
        let count = Mutex(0)
    }

    // The MSI-X messages the controller sent.
    final class Messages: Sendable {
        let count = Mutex(0)
    }

    // The checks the controller asked for, which the test fires when it chooses.
    final class Checks: Sendable {
        let waiting = Mutex<[(delay: Duration, work: @Sendable () -> Void)]>([])

        var delays: [Duration] { waiting.withLock { $0.map(\.delay) } }

        func fire() {
            for check in waiting.withLock({ waiting in
                defer { waiting = [] }
                return waiting
            }) {
                check.work()
            }
        }
    }

    // A high-speed device that sends back on its bulk IN endpoint what its bulk OUT endpoint took.
    final class Loopback: USBBuiltInDevice, Sendable {
        let speed = USBSpeed.high
        let held = Mutex(Data())
        let stalls = Mutex(false)
        let wake = Mutex<(@Sendable () -> Void)?>(nil)
        // The data stage of each control request it took.
        let controlData = Mutex<[Data]>([])

        func connect(wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = wake }
        }

        func reset() {
            held.withLock { $0 = Data() }
        }

        func control(_ setup: USBSetup, data: Data) -> Data? {
            controlData.withLock { $0.append(data) }
            return Data()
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

        // What it holds goes nowhere: the test's device has no saved state.
        func capture() -> DeviceState {
            .stateless
        }

        func restore(_ state: DeviceState) throws {}
    }

    // Producer rings of 16 TRBs, or as many as given, whose last is a Link TRB back to the start; the event ring has
    // 16 TRBs too.
    final class Ring {
        let base: UInt64
        let size: Int
        var index = 0
        var cycle = true

        init(base: UInt64, size: Int = 16) {
            self.base = base
            self.size = size
        }
    }

    let commandRing = Ring(base: Self.commands)
    let controlRing = Ring(base: Self.control)
    let interruptRing = Ring(base: Self.interrupt)
    let bulkOutRing = Ring(base: Self.bulkOut)
    let bulkInRing = Ring(base: Self.bulkIn)
    let eventRing = Ring(base: Self.events)
    let isochronousOutRing = Ring(base: Self.isochronousOut)
    let feedbackRing = Ring(base: Self.isochronousFeedback)
    let isochronousInRing = Ring(base: Self.isochronousIn)

    init() {
        self.init(onItsOwnQueue: false)
    }

    // With the test's clock and checks, or the host's uptime and the controller's own queue. Keys go without the
    // keyboard's pace unless the test gives it; `fourth` is on port 4. Without `isochronousThread` the test moves
    // isochronous data itself, through `serviceIsochronous`.
    init(
        onItsOwnQueue: Bool, keyInterval: Duration = .zero, memorySize: Int = 1 << 20, fourth: (any USBDevice)? = nil,
        isochronousThread: Bool = false, expressEndpoint: Bool = false, switched: [Int: any USBDevice] = [:]
    ) {
        // The keyboard's budget: on the host's uptime with the controller's own queue, which ends the typing of a test
        // that stopped taking reports; else on a clock that stands still, since USBInputTests runs it out and a loaded
        // Mac's slow turns would end typing early.
        input =
            onItsOwnQueue
            ? USBInput(keyInterval: keyInterval) : USBInput(keyInterval: keyInterval, budgetClock: ManualClock())
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: memorySize, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: memorySize)
        memory = GuestMemory(base: Self.base, size: UInt64(memorySize), pointer: pointer)
        let (line, clock, checks, notices, messages) = (line, clock, checks, notices, messages)
        let guestClock: @Sendable () -> Duration
        if onItsOwnQueue {
            guestClock = { Duration.nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) }
        } else {
            guestClock = { clock.now.withLock { $0 } }
        }
        let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = { delay, work in
            checks.waiting.withLock { $0.append((delay, work)) }
        }
        let devices: [(any USBDevice)?] = [
            input.keyboard, input.tablet, loopback, fourth, nil, nil, nil, nil, isochronous, input.mouse,
        ]
        connected = devices.indices.filter { devices[$0] != nil }.map { UInt64($0 + 1) }
        controller = XHCIController(
            memory: memory, devices: devices, switched: switched,
            interruptLine: { level in line.level.withLock { $0 = level } },
            sendMessage: { _, _ in messages.count.withLock { $0 += 1 } },
            guestClock: guestClock, after: onItsOwnQueue ? nil : after,
            notice: { line in notices.lines.withLock { $0.append(line) } }, isochronousThread: isochronousThread,
            expressEndpoint: expressEndpoint)
        controller.writeConfiguration(0b110, at: 0x04, width: 2)
        let powerEvents = powerEvents
        controller.sendPowerEvents { powerEvents.count.withLock { $0 += 1 } }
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
        // The reset left CSC on each connected port, which posts its event once the controller runs (4.19.4).
        #expect(events().map { $0.parameter >> 24 } == connected)
        set(0x1020, 0b11)
    }

    func enqueue(_ ring: Ring, _ parameter: UInt64, status: UInt32 = 0, control: UInt32) {
        let address = ring.base + UInt64(ring.index * 16)
        memory.store(parameter, at: address)
        memory.store(status, at: address + 8)
        memory.store(control | (ring.cycle ? 1 : 0), at: address + 12)
        ring.index += 1
        if ring.index == ring.size - 1 {
            let link = ring.base + UInt64(ring.size - 1) * 16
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

    func controlTransfer(_ setup: USBSetup, length: Int, ioc: Bool = true, buffer: UInt64 = buffer) {
        let packet =
            UInt64(setup.requestType) | UInt64(setup.request) << 8 | UInt64(setup.value) << 16
            | UInt64(setup.index) << 32 | UInt64(setup.length) << 48
        let transferType: UInt32 = length == 0 ? 0 : setup.isIn ? 3 : 2
        enqueue(controlRing, packet, status: 8, control: 2 << 10 | 1 << 6 | transferType << 16)
        if length > 0 {
            enqueue(
                controlRing, buffer, status: UInt32(length), control: 3 << 10 | 1 << 2 | (setup.isIn ? 1 << 16 : 0))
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
        prepareAddress(port: port, speed: speed, packetSize: packetSize)
        set(0x440 + UInt64(port - 1) * 0x10, 1 << 4 | 1 << 9)
        #expect(nextEvent()?.parameter == UInt64(port) << 24)
        let addressed = try #require(command(11, parameter: Self.inputContext, slot: slot))
        #expect(addressed.status >> 24 == 1)
        return slot
    }

    // The input context of an Address Device for the device on `port`.
    func prepareAddress(port: UInt32, speed: UInt32, packetSize: UInt32) {
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b11), at: Self.inputContext + 4)
        // Slot context: one context entry, the speed and the root hub port.
        memory.store(UInt32(1 << 27 | speed << 20), at: Self.inputContext + 0x20)
        memory.store(UInt32(port << 16), at: Self.inputContext + 0x24)
        // Control endpoint: 3 errors, control type, the packet size, the ring with cycle 1.
        memory.store(UInt32(3 << 1 | 4 << 3 | packetSize << 16), at: Self.inputContext + 0x40 + 4)
        memory.store(Self.control | 1, at: Self.inputContext + 0x40 + 8)
    }

    // The loopback device on port 3, with endpoint 2 OUT at DCI 4 and endpoint 1 IN at DCI 3.
    func configureLoopback() throws -> UInt32 {
        try configureBulk(port: 3)
    }

    // A high-speed device with a bulk IN endpoint 1 at DCI 3, whose ring is `inRing`, and a bulk OUT endpoint 2 at
    // DCI 4, whose ring is `outRing`.
    func configureBulk(port: UInt32, inRing: UInt64 = bulkIn, outRing: UInt64 = bulkOut) throws -> UInt32 {
        let slot = try address(port: port, speed: 3, packetSize: 64)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b11001), at: Self.inputContext + 4)
        memory.store(UInt32(4 << 27 | 3 << 20), at: Self.inputContext + 0x20)
        for (index, type, ring) in [(3, UInt32(6), inRing), (4, UInt32(2), outRing)] {
            let endpoint = Self.inputContext + 0x20 * UInt64(index + 1)
            memory.store(UInt32(3 << 1 | type << 3 | 512 << 16), at: endpoint + 4)
            memory.store(ring | 1, at: endpoint + 8)
        }
        let configured = try #require(command(12, parameter: Self.inputContext, slot: slot))
        #expect(configured.status >> 24 == 1)
        return slot
    }

    // The keyboard or the tablet, whichever the slot is: each has its interrupt IN endpoint at DCI 3.
    func configureHID(_ slot: UInt32) throws {
        controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(nextEvent()?.status == 1 << 24)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b1001), at: Self.inputContext + 4)
        memory.store(UInt32(3 << 27 | 1 << 20), at: Self.inputContext + 0x20)
        // DCI 3, endpoint 1 IN: interrupt IN type, 8-byte packets, an interval of 2^3 x 125 µs as Windows and Linux
        // give a full-speed bInterval of 1 ms.
        let endpoint = Self.inputContext + 0x20 * 4
        memory.store(UInt32(3 << 16), at: endpoint)
        memory.store(UInt32(3 << 1 | 7 << 3 | 8 << 16), at: endpoint + 4)
        memory.store(Self.interrupt | 1, at: endpoint + 8)
        let configured = try #require(command(12, parameter: Self.inputContext, slot: slot))
        #expect(configured.status >> 24 == 1)
    }

    func advance(_ duration: Duration) {
        clock.now.withLock { $0 += duration }
    }

    func portRegister(_ port: Int) -> UInt64 {
        0x440 + UInt64(port - 1) * 0x10
    }

    func linkState(_ port: Int) -> UInt64 {
        register(portRegister(port)) >> 5 & 0xF
    }

    // Writes the Port Link State with LWS, as drivers suspend and resume a port (4.15.1, 4.15.2).
    func link(port: Int, _ state: UInt64) {
        set(portRegister(port), 1 << 16 | state << 5 | 1 << 9)
    }

    func clearLinkChange(port: Int) {
        set(portRegister(port), 1 << 22 | 1 << 9)
    }

    func linkChanged(_ port: Int) -> Bool {
        register(portRegister(port)) & 1 << 22 != 0
    }

    // A ring the driver starts over at its base, as for a device it enumerates again.
    func restart(_ ring: Ring) {
        memory.write(Data(count: 16 * 16), at: ring.base)
        ring.index = 0
        ring.cycle = true
    }

    // An interrupt IN TD that took a report: a full one, or a short one from the tablet.
    func tookAReport() -> Bool {
        guard let event = nextEvent(), event.kind == .transferEvent else { return false }
        return [1, 13].contains(event.status >> 24)
    }

    // A standard request to the device with no data stage, such as SET_FEATURE: the status stage's completion code.
    func feature(_ request: UInt8, value: UInt16) -> UInt32? {
        controlTransfer(USBSetup(requestType: 0x00, request: request, value: value), length: 0)
        return nextEvent().map { $0.status >> 24 }
    }

    func status() throws -> Data {
        controlTransfer(USBSetup(requestType: 0x80, request: 0x00, length: 2), length: 2)
        #expect(nextEvent()?.status == 1 << 24)
        return try #require(memory.read(Self.buffer, count: 2))
    }

    // Stop Endpoint, with SP when software stops it to suspend the device (4.15.1.1): its Transfer Event, then the
    // command's completion.
    func stopEndpoint(slot: UInt32, _ endpoint: UInt32, suspend: Bool) -> [TRB] {
        guard let stopped = command(15, slot: slot, flags: endpoint << 16 | (suspend ? 1 << 23 : 0)) else { return [] }
        return [stopped] + [nextEvent()].compactMap(\.self)
    }

    // An 8-byte interrupt IN TD whose buffer is `buffer`.
    func queueReportTD(into buffer: UInt64) {
        enqueue(interruptRing, buffer, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
    }

    func ringReports(_ slot: UInt32) {
        set(0x2000 + UInt64(slot) * 4, 3)
    }

    func events() -> [TRB] {
        var events: [TRB] = []
        while let event = nextEvent() {
            events.append(event)
        }
        return events
    }

    // A HID device on its port, configured, with DEVICE_REMOTE_WAKEUP set when armed.
    func configuredHID(port: Int, armed: Bool) throws -> UInt32 {
        start()
        let slot = try address(port: UInt32(port), speed: 1, packetSize: 8)
        try configureHID(slot)
        if armed {
            #expect(feature(0x03, value: 1) == 1)
        }
        return slot
    }

    // Two reports on the port's device: a key's press and release, or two positions of the pointer.
    func twoReports(on port: Int) async throws {
        if port == 1 {
            try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        } else {
            try await input.perform([.move(to: DisplayPoint(x: 10, y: 20))], width: 800, height: 600)
            try await input.perform([.move(to: DisplayPoint(x: 30, y: 40))], width: 800, height: 600)
        }
    }

    static func reports(on port: Int) -> [Data] {
        port == 1
            ? [USBInput.keyboardReport(modifiers: 0, keys: [0x04]), USBInput.keyboardReport(modifiers: 0)]
            : [
                USBInput.tabletReport(DisplayPoint(x: 10, y: 20), width: 800, height: 600, buttons: 0),
                USBInput.tabletReport(DisplayPoint(x: 30, y: 40), width: 800, height: 600, buttons: 0),
            ]
    }

    // MARK: - Tests

    @Test func describesItselfAndItsPorts() {
        #expect(controller.readBAR(0, at: 0, width: 1) == 0x40)
        #expect(controller.readBAR(0, at: 2, width: 2) == 0x0100)
        // The Supported Protocol capabilities name USB 2.0 for ports 1 to 20, then USB 3.0 for ports 21 to 28.
        #expect(register(0x20) == 0x0200_0402)
        #expect(register(0x28) == 0x1401)
        #expect(register(0x30) == 0x0300_0002)
        #expect(register(0x38) == 0x0815)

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

    @Test(.timeLimit(.minutes(1))) func enumeratesTheKeyboardAndDeliversItsReports() async throws {
        start()
        let slot = try addressKeyboard()
        #expect(memory.load(UInt32.self, at: Self.output + 12).map { $0 >> 27 } == 2, "addressed")

        controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18), length: 18)
        let descriptor = try #require(memory.read(Self.buffer, count: 18))
        #expect(descriptor[0] == 18)
        #expect(Array(descriptor[8..<12]) == [0x09, 0x12, 0x01, 0x00], "the table's keyboard, 1209:0001")
        let completed = try #require(nextEvent())
        #expect(completed.kind == .transferEvent)
        #expect(completed.status == 1 << 24)
        #expect(completed.control >> 24 == slot)
        #expect(completed.control >> 16 & 0x1F == 1)

        try configureHID(slot)
        #expect(memory.load(UInt32.self, at: Self.output + 12).map { $0 >> 27 } == 3, "configured")

        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + 4, 3)
        #expect(nextEvent() == nil, "nothing to report yet")

        // No key ups: they would wait up to the budget for the TD the test posts after the action (ADR-0066).
        try await input.perform([.keyDown(.shift), .keyDown(.a)], width: 800, height: 600)
        let report = try #require(nextEvent())
        #expect(report.status == 1 << 24)
        #expect(report.parameter == Self.interrupt)
        #expect(memory.read(Self.buffer + 0x100, count: 8) == Data([0x02, 0, 0, 0, 0, 0, 0, 0]))

        enqueue(interruptRing, Self.buffer + 0x100, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + 4, 3)
        #expect(nextEvent() == nil, "the next report waits for the endpoint's interval")
        advance(.milliseconds(1))
        checks.fire()
        #expect(nextEvent()?.status == 1 << 24)
        #expect(memory.read(Self.buffer + 0x100, count: 8) == Data([0x02, 0, 0x04, 0, 0, 0, 0, 0]))
    }

    // Windows cancels a transfer by stopping its endpoint, and waits two seconds for the TD's Stopped event.
    @Test(.timeLimit(.minutes(1))) func reportsATDLeftOnTheRingWhenItsEndpointStops() async throws {
        start()
        let slot = try addressKeyboard()
        try configureHID(slot)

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
        try await input.perform([.keyDown(.a)], width: 800, height: 600)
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

    // Report 1: the ID, then the buttons, X and Y, the wheel and the pan (ADR-0113).
    @Test(.timeLimit(.minutes(1))) func turnsActionsIntoReports() async throws {
        #expect(
            USBInput.tabletReport(DisplayPoint(x: 399, y: 0), width: 800, height: 600, buttons: 1)
                == Data([1, 1, 0xEB, 0x3F, 0x1B, 0x00, 0, 0]))
        await #expect(throws: InputError.self) {
            try await input.perform([.move(to: DisplayPoint(x: 800, y: 0))], width: 800, height: 600)
        }
    }

    // MARK: - Suspend and remote wakeup (ADR-0059)

    // Port 1 holds the keyboard, port 2 the tablet. The driver stops the endpoint, suspends the port, and resumes it
    // once the device signals; the reports then go to the TDs in order, each once.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 2])
    func wakesASuspendedPortForInput(port: Int) async throws {
        let slot = try configuredHID(port: port, armed: true)
        #expect(try status() == Data([0x02, 0]))
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        #expect(nextEvent() == nil)
        #expect(stopEndpoint(slot: slot, 3, suspend: true).map { $0.status >> 24 } == [26, 1])
        link(port: port, 3)
        #expect(linkState(port) == 3)
        #expect(nextEvent() == nil)

        try await twoReports(on: port)
        #expect(checks.delays == [XHCIController.wakeDelay])
        advance(.milliseconds(5))
        checks.fire()
        let woken = try #require(nextEvent())
        #expect(woken.kind == .portStatusChange && woken.parameter >> 24 == UInt64(port))
        #expect(linkState(port) == 15 && linkChanged(port))
        #expect(nextEvent() == nil, "no Transfer Event while the port resumes")

        clearLinkChange(port: port)
        link(port: port, 0)
        #expect(linkState(port) == 0 && linkChanged(port))
        #expect(nextEvent()?.kind == .portStatusChange)

        let reports = Self.reports(on: port)
        ringReports(slot)
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x100, count: reports[0].count) == reports[0])
        queueReportTD(into: Self.buffer + 0x200)
        advance(.milliseconds(1))
        ringReports(slot)
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x200, count: reports[1].count) == reports[1])
        queueReportTD(into: Self.buffer + 0x300)
        ringReports(slot)
        #expect(nextEvent() == nil, "a third TD waits")

        #expect(feature(0x01, value: 1) == 1)
        #expect(try status() == Data([0, 0]))
        #expect(
            notices.lines.withLock { $0 } == [
                "xHCI port \(port) suspended, remote wakeup on",
                "xHCI port \(port) resumed by its device after 5 ms in U3",
                "xHCI port \(port) back in U0 after 5 ms in U3",
            ])
    }

    @Test(.timeLimit(.minutes(1)))
    func waitsFiveMillisecondsOfGuestTimeBeforeWaking() async throws {
        _ = try configuredHID(port: 1, armed: true)
        try await input.perform([.keyDown(.a)], width: 800, height: 600)
        link(port: 1, 3)
        #expect(checks.delays == [.milliseconds(5)])
        #expect(nextEvent() == nil)
        try await input.perform([.keyUp(.a)], width: 800, height: 600)
        #expect(checks.delays == [.milliseconds(5)], "a second report schedules nothing more")

        advance(.milliseconds(4))
        checks.fire()
        #expect(nextEvent() == nil)
        #expect(checks.delays == [.milliseconds(1)])
        // The guest's counter stood still, as while the machine holds the guest.
        checks.fire()
        #expect(nextEvent() == nil)
        #expect(checks.delays == [XHCIController.heldRecheck])
        advance(.milliseconds(1))
        checks.fire()
        #expect(nextEvent()?.kind == .portStatusChange)
        #expect(linkState(1) == 15)
    }

    // The guest resumes the port itself, writing Resume and then U0 (xHCI 4.15.2.2).
    @Test(.timeLimit(.minutes(1)))
    func holdsInputOfAPortSuspendedWithoutRemoteWakeup() async throws {
        let slot = try configuredHID(port: 1, armed: false)
        link(port: 1, 3)
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        #expect(checks.delays.isEmpty)
        #expect(nextEvent() == nil)
        #expect(linkState(1) == 3)

        link(port: 1, 15)
        #expect(linkState(1) == 15 && !linkChanged(1))
        link(port: 1, 0)
        #expect(linkChanged(1))
        #expect(nextEvent()?.kind == .portStatusChange)

        queueReportTD(into: Self.buffer + 0x100)
        queueReportTD(into: Self.buffer + 0x200)
        ringReports(slot)
        #expect(tookAReport())
        advance(.milliseconds(1))
        checks.fire()
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x100, count: 8) == USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
        #expect(memory.read(Self.buffer + 0x200, count: 8) == USBInput.keyboardReport(modifiers: 0))
        queueReportTD(into: Self.buffer + 0x300)
        ringReports(slot)
        #expect(nextEvent() == nil)
        #expect(notices.lines.withLock { $0 }.first == "xHCI port 1 suspended, remote wakeup off")
    }

    // A real controller's schedule goes on for an endpoint the driver did not stop before the suspend.
    @Test(.timeLimit(.minutes(1)))
    func servesAWaitingTDWhenItsPortReturnsToU0() async throws {
        let slot = try configuredHID(port: 1, armed: false)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        #expect(nextEvent() == nil)
        link(port: 1, 3)
        try await input.perform([.keyDown(.a)], width: 800, height: 600)
        #expect(nextEvent() == nil)

        link(port: 1, 0)
        #expect(events().map(\.kind) == [.portStatusChange, .transferEvent])
        #expect(memory.read(Self.buffer + 0x100, count: 8) == USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
    }

    // USB 2.0 9.1.1.6: a reset turns remote wakeup off.
    @Test(.timeLimit(.minutes(1)))
    func clearsRemoteWakeupOnAPortReset() async throws {
        _ = try configuredHID(port: 1, armed: true)
        #expect(try status() == Data([0x02, 0]))
        #expect(command(10, slot: 1)?.status == 1 << 24)
        set(portRegister(1), 1 << 17 | 1 << 21 | 1 << 22 | 1 << 9)
        restart(controlRing)
        restart(interruptRing)
        let slot = try address(port: 1, speed: 1, packetSize: 8)
        try configureHID(slot)
        #expect(try status() == Data([0, 0]))

        link(port: 1, 3)
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        #expect(checks.delays.isEmpty)
        #expect(nextEvent() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func deliversEachReportOnceAcrossTwoSuspends() async throws {
        let slot = try configuredHID(port: 1, armed: true)
        var buffers: [UInt64] = []
        func queue() {
            let buffer = Self.buffer + 0x100 + UInt64(buffers.count) * 0x10
            queueReportTD(into: buffer)
            buffers.append(buffer)
        }
        queue()
        ringReports(slot)
        for key in [Key.a, .b] {
            #expect(stopEndpoint(slot: slot, 3, suspend: true).count == 2)
            link(port: 1, 3)
            try await input.perform([.press(Keystroke(key))], width: 800, height: 600)
            advance(XHCIController.wakeDelay)
            checks.fire()
            #expect(nextEvent()?.kind == .portStatusChange)
            clearLinkChange(port: 1)
            link(port: 1, 0)
            #expect(nextEvent()?.kind == .portStatusChange)
            clearLinkChange(port: 1)
            ringReports(slot)
            #expect(tookAReport())
            queue()
            advance(.milliseconds(1))
            ringReports(slot)
            #expect(tookAReport())
            queue()
            ringReports(slot)
            #expect(nextEvent() == nil)
        }

        let reports = buffers.map { memory.read($0, count: 8) }
        #expect(
            reports == [
                USBInput.keyboardReport(modifiers: 0, keys: [0x04]), USBInput.keyboardReport(modifiers: 0),
                USBInput.keyboardReport(modifiers: 0, keys: [0x05]), USBInput.keyboardReport(modifiers: 0),
                Data(count: 8),
            ])
    }

    // xHCI 4.19.2: a halted controller posts no event, and its port still resumes with PLC and PCD set; the event
    // comes when the controller runs again.
    @Test(.timeLimit(.minutes(1)))
    func setsResumeWithoutAnEventWhileHalted() async throws {
        _ = try configuredHID(port: 1, armed: true)
        for port in [1, 2, 3, 9, 10] {
            set(portRegister(port), 0x7F << 17 | 1 << 9)
        }
        link(port: 1, 3)
        set(0x40, 0b100)
        #expect(register(0x44) & 1 == 1, "halted")
        set(0x44, 1 << 4)
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        advance(XHCIController.wakeDelay)
        checks.fire()
        #expect(linkState(1) == 15 && linkChanged(1))
        #expect(register(0x44) & 1 << 4 != 0, "port change detect")
        #expect(nextEvent() == nil)

        set(0x40, 0b101)
        let started = try #require(nextEvent())
        #expect(started.kind == .portStatusChange && started.parameter >> 24 == 1)
        #expect(nextEvent() == nil)
        clearLinkChange(port: 1)
        link(port: 1, 0)
        #expect(linkState(1) == 0)
        #expect(nextEvent()?.kind == .portStatusChange)
    }

    // A port reset ends the suspension, also one asked for in the same write.
    @Test(.timeLimit(.minutes(1)))
    func resetsAPortSuspendedInTheSameWrite() async throws {
        _ = try configuredHID(port: 1, armed: true)
        set(portRegister(1), 0x7F << 17 | 1 << 9)
        set(portRegister(1), 1 << 16 | 3 << 5 | 1 << 4 | 1 << 9)
        #expect(linkState(1) == 0)
        #expect(nextEvent()?.kind == .portStatusChange)
        #expect(notices.lines.withLock { $0 }.isEmpty)

        controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(feature(0x03, value: 1) == 1)
        try await input.perform([.keyDown(.a)], width: 800, height: 600)
        #expect(!input.keyboard.isWaking)
        #expect(checks.delays.isEmpty)
    }

    // Table 4-10: resume signaling on a disabled port has no effect.
    @Test(.timeLimit(.minutes(1)))
    func neverWakesADisabledPort() async throws {
        _ = try configuredHID(port: 1, armed: true)
        link(port: 1, 3)
        set(portRegister(1), 1 << 1 | 1 << 9)
        #expect(register(portRegister(1)) & 0b10 == 0, "disabled")
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        #expect(!input.keyboard.isWaking)
        advance(XHCIController.wakeDelay)
        checks.fire()
        #expect(linkState(1) == 3 && !linkChanged(1))
        #expect(nextEvent() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func writesNothingAfterItStops() async throws {
        _ = try configuredHID(port: 1, armed: true)
        link(port: 1, 3)
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        #expect(checks.delays == [XHCIController.wakeDelay])
        let port = register(portRegister(1))

        controller.stop()
        advance(XHCIController.wakeDelay)
        checks.fire()
        try await input.perform([.press(Keystroke(.b))], width: 800, height: 600)
        #expect(register(portRegister(1)) == port)
        #expect(nextEvent() == nil)
        #expect(checks.delays.isEmpty)
    }

    // A guest that suspends and resumes its port in a loop gets one check and 16 lines a minute.
    @Test(.timeLimit(.minutes(1)))
    func boundsChecksAndLinesUnderALinkLoop() async throws {
        _ = try configuredHID(port: 1, armed: true)
        try await input.perform([.keyDown(.a)], width: 800, height: 600)
        for _ in 0..<1000 {
            link(port: 1, 3)
            link(port: 1, 0)
        }
        #expect(checks.delays.count == 1)
        #expect(notices.lines.withLock { $0.count } == XHCIController.linesPerMinute)

        advance(.seconds(60))
        link(port: 1, 3)
        let last = try #require(notices.lines.withLock { $0.last })
        #expect(
            last.wholeMatch(of: /xHCI port 1 suspended, remote wakeup on \(1984 more since \d\d:\d\d:\d\d\)/) != nil,
            "\(last)")
    }

    // The check runs on the controller's queue by the host's clock, off the thread that wrote the port.
    @Test(.timeLimit(.minutes(1)))
    func wakesThePortFromItsOwnQueue() async throws {
        let fixture = XHCITests(onItsOwnQueue: true)
        _ = try fixture.configuredHID(port: 1, armed: true)
        fixture.link(port: 1, 3)
        try await fixture.input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        let deadline = ContinuousClock.now + .seconds(10)
        while fixture.linkState(1) != 15, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(fixture.linkState(1) == 15)
        #expect(fixture.nextEvent()?.kind == .portStatusChange)
    }

    // MARK: - Suspend to idle (ADR-0178)

    // As Linux's xhci_suspend and pci_prepare_to_sleep leave it; returns the Power Management capability's offset.
    func suspendTheSystem(port: Int, pme: Bool = true) throws -> Int {
        for number in connected {
            set(portRegister(Int(number)), 0x7F << 17 | 1 << 9)
        }
        link(port: port, 3)
        set(0x40, 0b100)
        #expect(register(0x44) & 1 == 1, "halted")
        let capability = try #require(controller.powerManagement)
        controller.writeConfiguration(1 << 15 | (pme ? 1 << 8 : 0) | 0b11, at: capability + 4, width: 2)
        #expect(controller.powerState == .d3hot)
        return capability
    }

    // A halted controller cannot interrupt, so the PM_PME message wakes the guest and the event follows its start.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 2])
    func wakesASuspendedGuestWithAPME(port: Int) async throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        _ = try fixture.configuredHID(port: port, armed: true)
        let capability = try fixture.suspendTheSystem(port: port)
        #expect(fixture.controller.decodedBARs.isEmpty, "a function in D3hot decodes no memory")

        try await fixture.twoReports(on: port)
        #expect(fixture.powerEvents.count.withLock { $0 } == 0, "the device waits 5 ms of idle bus first")
        fixture.advance(XHCIController.wakeDelay)
        fixture.checks.fire()
        #expect(fixture.powerEvents.count.withLock { $0 } == 1)
        #expect(fixture.linkState(port) == 15 && fixture.linkChanged(port))
        #expect(fixture.register(0x44) & 1 << 4 != 0, "port change detect")
        #expect(fixture.controller.readConfiguration(at: capability + 4, width: 2) == 1 << 15 | 1 << 8 | 1 << 3 | 0b11)

        try await fixture.twoReports(on: port)
        #expect(fixture.powerEvents.count.withLock { $0 } == 1, "one message for one wake")

        // The PCI core's resume: D0, PME off and its status cleared; then xhci_resume starts the controller.
        fixture.controller.writeConfiguration(1 << 15, at: capability + 4, width: 2)
        #expect(fixture.controller.powerState == .d0)
        #expect(fixture.controller.readConfiguration(at: capability + 4, width: 2) == 1 << 3)
        fixture.set(0x40, 0b101)
        let woken = try #require(fixture.nextEvent())
        #expect(woken.kind == .portStatusChange && woken.parameter >> 24 == UInt64(port))
        #expect(fixture.nextEvent() == nil)
        fixture.clearLinkChange(port: port)
        fixture.link(port: port, 0)
        #expect(fixture.nextEvent()?.kind == .portStatusChange)
        #expect(
            fixture.notices.lines.withLock { $0 }.contains("xHCI port \(port) woke the guest with a PME"),
            "\(fixture.notices.lines.withLock { $0 })")
    }

    // While the controller runs in D0 the wake is an event and an interrupt, as before, and no PME.
    @Test(.timeLimit(.minutes(1)))
    func sendsNoPMEWhileTheControllerRuns() async throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        _ = try fixture.configuredHID(port: 1, armed: true)
        fixture.link(port: 1, 3)
        try await fixture.input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        fixture.advance(XHCIController.wakeDelay)
        fixture.checks.fire()
        #expect(fixture.nextEvent()?.kind == .portStatusChange)
        #expect(fixture.powerEvents.count.withLock { $0 } == 0)
        let capability = try #require(fixture.controller.powerManagement)
        #expect(fixture.controller.readConfiguration(at: capability + 4, width: 2) & 1 << 15 == 0)
    }

    // PCI Bus Power Management Interface 1.2, 3.2.4: PME_Status is set whatever PME_En says.
    @Test(.timeLimit(.minutes(1)))
    func signalsAWakeThatCameWhilePMEWasOffOnceItIsOn() async throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        _ = try fixture.configuredHID(port: 1, armed: true)
        let capability = try fixture.suspendTheSystem(port: 1, pme: false)
        try await fixture.input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        fixture.advance(XHCIController.wakeDelay)
        fixture.checks.fire()
        #expect(fixture.powerEvents.count.withLock { $0 } == 0)
        #expect(fixture.controller.readConfiguration(at: capability + 4, width: 2) & 1 << 15 != 0)
        #expect(
            fixture.notices.lines.withLock { $0 }.contains(
                "xHCI port 1 resumed with the controller halted and PME off"))
        fixture.controller.writeConfiguration(1 << 8 | 0b11, at: capability + 4, width: 2)
        #expect(fixture.powerEvents.count.withLock { $0 } == 1)

        let unarmed = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        _ = try unarmed.configuredHID(port: 1, armed: false)
        _ = try unarmed.suspendTheSystem(port: 1)
        try await unarmed.input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        unarmed.advance(XHCIController.wakeDelay)
        unarmed.checks.fire()
        #expect(unarmed.powerEvents.count.withLock { $0 } == 0)
        #expect(unarmed.linkState(1) == 3)
    }

    // Windows' controller on bus 0.
    @Test(.timeLimit(.minutes(1)))
    func hasNoPMEOnBusZero() async throws {
        #expect(controller.powerManagement == nil)
        #expect(controller.readConfiguration(at: 0x41, width: 1) == 0, "MSI-X is the last capability")
        _ = try configuredHID(port: 1, armed: true)
        link(port: 1, 3)
        set(0x40, 0b100)
        try await input.perform([.press(Keystroke(.a))], width: 800, height: 600)
        advance(XHCIController.wakeDelay)
        checks.fire()
        #expect(linkState(1) == 15)
        #expect(powerEvents.count.withLock { $0 } == 0)
    }

    // MARK: - Save and Restore State (xHCI 4.23.2)

    // What xhci_suspend reads once the controller is halted, in 4.23.2's order.
    struct DriverRegisters {
        var command: UInt64
        var notification: UInt64
        var contexts: UInt64
        var configuration: UInt64
        var tableSize: UInt64
        var tableBase: UInt64
        var dequeue: UInt64
        var management: UInt64
        var moderation: UInt64
    }

    func register64(_ offset: UInt64) -> UInt64 {
        controller.readBAR(0, at: offset, width: 8)
    }

    // As Linux's lo_hi_writeq.
    func setDwords(_ offset: UInt64, _ value: UInt64) {
        set(offset, value & 0xFFFF_FFFF)
        set(offset + 4, value >> 32)
    }

    // MSI-X on, its one vector unmasked.
    func useMessages() {
        controller.writeConfiguration(1 << 15, at: 0x42, width: 2)
        set(0x3000 + 12, 0)
    }

    var sentMessages: Int { messages.count.withLock { $0 } }

    // xhci_suspend: Run/Stop off, the registers, CSS; then the PCI core's D3hot with PME.
    func saveAndSleep() throws -> DriverRegisters {
        for number in connected {
            set(portRegister(Int(number)), 0x7F << 17 | 1 << 9)
        }
        set(0x40, register(0x40) & ~1)
        #expect(register(0x44) & 1 == 1, "halted")
        let saved = DriverRegisters(
            command: register(0x40), notification: register(0x54), contexts: register64(0x70),
            configuration: register(0x78), tableSize: register(0x1028), tableBase: register64(0x1030),
            dequeue: register64(0x1038), management: register(0x1020), moderation: register(0x1024))
        set(0x40, saved.command | 1 << 8)
        #expect(register(0x44) & (1 << 8 | 1 << 10) == 0, "saved, without SRE")
        let capability = try #require(controller.powerManagement)
        controller.writeConfiguration(1 << 8 | 0b11, at: capability + 4, width: 2)
        #expect(controller.powerState == .d3hot)
        return saved
    }

    // The PCI core's D0, then xhci_resume: the registers back in 4.23.2's order, then CRS, still halted.
    func wakeAndRestore(_ saved: DriverRegisters) throws {
        let capability = try #require(controller.powerManagement)
        controller.writeConfiguration(1 << 15, at: capability + 4, width: 2)
        #expect(controller.powerState == .d0)
        set(0x40, saved.command)
        set(0x54, saved.notification)
        setDwords(0x70, saved.contexts)
        set(0x78, saved.configuration)
        set(0x1028, saved.tableSize)
        setDwords(0x1030, saved.tableBase)
        setDwords(0x1038, saved.dequeue)
        set(0x1020, saved.management)
        set(0x1024, saved.moderation)
        set(0x40, register(0x40) | 1 << 9)
    }

    // What xhci_irq does with an interrupt whose ring shows no new event: it moves nothing and clears EHB.
    func answerWithoutEvents() {
        set(0x1038, eventRing.base + UInt64(eventRing.index * 16) | 0b1000, width: 8)
    }

    // Without CRS giving the ring back after ERSTBA's write, every ERDP write interrupted again.
    @Test func restoresItsEventRingAcrossD3hot() throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        fixture.useMessages()
        fixture.start()
        for _ in 0..<3 {
            #expect(fixture.command(23)?.status == 1 << 24)
        }
        let saved = try fixture.saveAndSleep()
        let before = fixture.sentMessages
        try fixture.wakeAndRestore(saved)
        #expect(fixture.register(0x44) & 1 << 10 == 0, "no SRE")
        #expect(fixture.sentMessages == before, "the ring the restore set up holds no event of its own")
        #expect(fixture.register64(0x1038) == saved.dequeue)

        fixture.set(0x40, fixture.register(0x40) | 1)
        fixture.set(fixture.portRegister(1), 1 << 4 | 1 << 9)
        #expect(fixture.sentMessages == before + 1)
        let event = try #require(fixture.nextEvent(), "the event is at the driver's dequeue pointer")
        #expect(event.kind == .portStatusChange && event.parameter >> 24 == 1)
        #expect(fixture.nextEvent() == nil)
        for _ in 0..<3 {
            fixture.answerWithoutEvents()
        }
        #expect(fixture.sentMessages == before + 1, "one interrupt for one event")
        #expect(fixture.register(0x1020) & 1 == 0)
    }

    // The same with the legacy line.
    @Test func keepsTheLineDownAfterAnsweringAcrossD3hot() throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        fixture.start()
        #expect(fixture.command(23)?.status == 1 << 24)
        fixture.set(0x1020, 0b11)
        try fixture.wakeAndRestore(try fixture.saveAndSleep())
        #expect(!fixture.line.level.withLock { $0 })
        fixture.set(0x40, fixture.register(0x40) | 1)
        fixture.set(fixture.portRegister(1), 1 << 4 | 1 << 9)
        #expect(fixture.line.level.withLock { $0 })
        #expect(fixture.nextEvent()?.kind == .portStatusChange)
        fixture.set(0x1020, 0b11)
        fixture.answerWithoutEvents()
        #expect(!fixture.line.level.withLock { $0 })
        #expect(fixture.register(0x1020) & 1 == 0)
    }

    // SRE (5.4.2, 4.23.2.1); a Save State while running saves nothing.
    @Test func reportsASaveRestoreErrorWithoutASavedState() throws {
        start()
        set(0x40, 0b100)
        set(0x40, 0b100 | 1 << 9)
        #expect(register(0x44) & 1 << 10 != 0, "nothing saved")
        set(0x44, 1 << 10)
        #expect(register(0x44) & 1 << 10 == 0)

        set(0x40, 0b100 | 1 << 8)
        set(0x40, 0b101)
        set(0x40, 0b100)
        set(0x40, 0b100 | 1 << 9)
        #expect(register(0x44) & 1 << 10 != 0, "the controller ran after the save")
        set(0x40, 0b100 | 1 << 8)
        #expect(register(0x44) & 1 << 10 == 0, "a save starts without it")
        set(0x40, 0b100 | 1 << 9)
        #expect(register(0x44) & 1 << 10 == 0)

        set(0x40, 0b100 | 1 << 8)
        set(0x40, 0b10)
        restart(eventRing)
        start()
        set(0x40, 0b100)
        set(0x40, 0b100 | 1 << 9)
        #expect(register(0x44) & 1 << 10 != 0, "HCRST dropped the save")

        set(0x44, 1 << 10)
        set(0x40, 0b101)
        set(0x40, 0b101 | 1 << 8)
        set(0x40, 0b100)
        set(0x40, 0b100 | 1 << 9)
        #expect(register(0x44) & 1 << 10 != 0, "a running controller saved nothing")
    }

    // A memory snapshot taken while the guest sleeps keeps what Save State saved (ADR-0064).
    @Test func keepsTheSavedRingInAMemorySnapshot() throws {
        let fixture = XHCITests(onItsOwnQueue: false, expressEndpoint: true)
        fixture.start()
        #expect(fixture.command(23)?.status == 1 << 24)
        let registers = try fixture.saveAndSleep()
        fixture.controller.quiesce()
        let snapshot = try fixture.controller.capture()
        fixture.controller.reset()
        try fixture.controller.restore(snapshot)
        fixture.controller.resume()
        try fixture.wakeAndRestore(registers)
        #expect(fixture.register(0x44) & 1 << 10 == 0)
        fixture.set(0x40, fixture.register(0x40) | 1)
        fixture.set(fixture.portRegister(1), 1 << 4 | 1 << 9)
        #expect(fixture.nextEvent()?.kind == .portStatusChange)
    }

    // MARK: - Input at the endpoint's interval

    // A model of Windows' class queue (KeyboardDataQueueSize, 100): past 100 between two reads the oldest are lost.
    struct ClassQueue {
        var slots = [Data](repeating: Data(), count: 100)
        var written = 0
        var read = 0

        mutating func put(_ report: Data) {
            slots[written % slots.count] = report
            written += 1
        }

        mutating func take() -> [Data] {
            defer { read = written }
            return (read..<written).map { slots[$0 % slots.count] }
        }
    }

    // Two TDs on the interrupt endpoint, as Windows keeps them, with each one's buffer by its address.
    func postReportTDs(_ slot: UInt32) -> [UInt64: UInt64] {
        var buffers: [UInt64: UInt64] = [:]
        for buffer in [Self.buffer + 0x100, Self.buffer + 0x200] {
            buffers[Self.interrupt + UInt64(interruptRing.index * 16)] = buffer
            queueReportTD(into: buffer)
        }
        ringReports(slot)
        return buffers
    }

    // Reads as Windows does: each TD goes again from the interrupt that completed it, interrupts 125 µs apart.
    func readReports(
        _ count: Int, slot: UInt32, port: Int, buffers: [UInt64: UInt64]
    ) throws -> (reports: [Data], times: [Duration]) {
        var buffers = buffers
        var queue = ClassQueue()
        var reports: [Data] = []
        var times: [Duration] = []
        for _ in 0..<10_000 where reports.count < count {
            defer { advance(.microseconds(125)) }
            checks.fire()
            while let event = nextEvent() {
                if event.kind == .portStatusChange {
                    clearLinkChange(port: port)
                    if linkState(port) == 15 {
                        link(port: port, 0)
                        ringReports(slot)
                    }
                } else if [1, 13].contains(event.status >> 24),
                    let buffer = buffers.removeValue(forKey: event.parameter)
                {
                    queue.put(try #require(memory.read(buffer, count: port == 1 ? 8 : 7)))
                    times.append(clock.now.withLock { $0 })
                    buffers[Self.interrupt + UInt64(interruptRing.index * 16)] = buffer
                    queueReportTD(into: buffer)
                    ringReports(slot)
                }
            }
            reports += queue.take()
        }
        return (reports, times)
    }

    static func oneInterval(apart times: [Duration]) -> Bool {
        zip(times, times.dropFirst()).allSatisfy { $1 - $0 >= .milliseconds(1) }
    }

    // The characters of `text` that the keyboard reports press, Shift held or not.
    static func typed(_ reports: [Data], of text: String) throws -> String {
        var characters: [Int: Character] = [:]
        for (character, keystroke) in zip(text, try USKeyboardLayout.keystrokes(typing: text)) {
            let shift = keystroke.modifiers.contains(.shift) ? 0x100 : 0
            characters[Int(KeyboardUsage.of(keystroke.key)) | shift] = character
        }
        var down: Set<UInt8> = []
        var typed = ""
        for report in reports {
            let keys = Set(report.dropFirst(2).filter { $0 != 0 })
            let shift = report[report.startIndex] & 0x22 != 0 ? 0x100 : 0
            for key in keys.subtracting(down) {
                typed.append(characters[Int(key) | shift] ?? "?")
            }
            down = keys
        }
        return typed
    }

    // Text typed while Windows has the keyboard suspended with remote wakeup on: each report reaches the
    // reader once, in order, an interval after the one before; Shift is held across a run (ADR-0066).
    @Test(.timeLimit(.minutes(1)))
    func typesALongTextOneReportPerInterval() async throws {
        let text = "IeuS3Tk02ZY6BWzhlsoEBXBpyQzqck8gkN5Ua_Ns8k6t-JY1#USIFNQniMh4xfoPLaBUxuJrSXq8Fu3klju31G6BVJuA"
        let sent = try USKeyboardLayout.runs(typing: text).reduce(0) { $0 + $1.keyChanges }
        #expect(sent == 226)
        let slot = try configuredHID(port: 1, armed: true)
        let buffers = postReportTDs(slot)
        #expect(stopEndpoint(slot: slot, 3, suspend: true).count == 2)
        link(port: 1, 3)

        try await input.perform([.type(text)], width: 800, height: 600)
        let (reports, times) = try readReports(sent, slot: slot, port: 1, buffers: buffers)

        let typed = try Self.typed(reports, of: text)
        #expect(typed == text)
        #expect(reports.count == sent)
        #expect(Self.oneInterval(apart: times))
    }

    // At the keyboard's pace on the host's uptime, the guest's counter there: the guest takes each keyboard report at
    // least a key interval after the one two before it, whatever the delay of the one between (ADR-0066). One TD at a
    // time, so that the take the device stamped is the report's.
    @Test(.timeLimit(.minutes(1)))
    func keyboardReportsKeepThePaceOnTheGuestsCounter() async throws {
        let fixture = XHCITests(onItsOwnQueue: true, keyInterval: InputAction.keyInterval)
        let slot = try fixture.configuredHID(port: 1, armed: false)
        var buffers = [Self.interrupt + UInt64(fixture.interruptRing.index * 16): Self.buffer + 0x100]
        fixture.queueReportTD(into: Self.buffer + 0x100)
        fixture.ringReports(slot)
        let text = "aB!c"
        let count = try USKeyboardLayout.runs(typing: text).reduce(0) { $0 + $1.keyChanges }
        let input = fixture.input
        let typing = Task { try await input.perform([.type(text)], width: 800, height: 600) }
        var reports: [Data] = []
        var taken: [ContinuousClock.Instant] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while reports.count < count, ContinuousClock.now < deadline {
            while let event = fixture.nextEvent() {
                guard [1, 13].contains(event.status >> 24), let buffer = buffers.removeValue(forKey: event.parameter)
                else { continue }
                reports.append(try #require(fixture.memory.read(buffer, count: 8)))
                taken.append(try #require(input.keyboard.lastTaken))
                buffers[Self.interrupt + UInt64(fixture.interruptRing.index * 16)] = buffer
                fixture.queueReportTD(into: buffer)
                fixture.ringReports(slot)
            }
            try await Task.sleep(for: .microseconds(200))
        }
        try await typing.value

        #expect(try Self.typed(reports, of: text) == text)
        #expect(reports.count == count)
        #expect(USBInputTests.keepThePace(taken, InputAction.keyInterval), "\(USBInputTests.spans(taken))")
    }

    // A drag across 20 points gives the tablet 155 reports.
    @Test(.timeLimit(.minutes(1)))
    func dragsOneReportPerInterval() async throws {
        let slot = try configuredHID(port: 2, armed: false)
        let buffers = postReportTDs(slot)
        let path = (0..<20).map { DisplayPoint(x: 10 + 30 * $0, y: 300) }

        try await input.perform([.drag(path: path, button: .left, modifiers: [])], width: 800, height: 600)
        let steps = (path.count - 1) * USBInput.dragSteps
        let (reports, times) = try readReports(steps + 3, slot: slot, port: 2, buffers: buffers)

        let (buttons, x) = (USBInput.PointerReport.buttons, USBInput.PointerReport.x)
        #expect(reports.map { $0[$0.startIndex + buttons] } == [0] + Array(repeating: 1, count: steps + 1) + [0])
        let xs = reports.map { Int($0[$0.startIndex + x]) | Int($0[$0.startIndex + x + 1]) << 8 }
        #expect(xs == xs.sorted() && Set(xs).count == steps + 1)
        #expect(Self.oneInterval(apart: times))
    }

    // MARK: - Guest addresses outside RAM (ADR-0103)

    // A disc whose reads at or past 1 MiB wait until the test opens it.
    final class HeldDisc: Sendable {
        let gate = DispatchSemaphore(value: 0)
        let held = Mutex(false)

        func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
            if offset >= 1 << 20 {
                held.withLock { $0 = true }
                gate.wait()
            }
            return pread(descriptor, buffer, count, offset)
        }
    }

    // TRBs one after another from `base`, with no Link: a ring longer than its TDs.
    final class LinearRing {
        let base: UInt64
        var index = 0

        init(base: UInt64) {
            self.base = base
        }

        var next: UInt64 { base + UInt64(index * 16) }
    }

    func lay(_ ring: LinearRing, _ parameter: UInt64, status: UInt32, control: UInt32) {
        memory.store(parameter, at: ring.next)
        memory.store(status, at: ring.next + 8)
        memory.store(control | 1, at: ring.next + 12)
        ring.index += 1
    }

    func eventually(_ condition: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    func nextEventWithin() -> TRB? {
        var event: TRB?
        _ = eventually {
            event = nextEvent()
            return event != nil
        }
        return event
    }

    // A Command Block Wrapper on the bulk OUT ring, or on `ring`, which the device takes at once. Its data phase is
    // IN unless `out`.
    func sendCommand(
        _ slot: UInt32, _ cdb: [UInt8], expecting length: UInt32, tag: UInt32, out: Bool = false,
        ring: LinearRing? = nil
    ) -> TRB? {
        var wrapper = Data("USBC".utf8)
        for value in [tag, length] {
            withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
        }
        wrapper.append(contentsOf: [length == 0 || out ? 0x00 : 0x80, 0, UInt8(cdb.count)])
        wrapper.append(contentsOf: cdb + [UInt8](repeating: 0, count: 16 - cdb.count))
        memory.write(wrapper, at: Self.buffer + 0x8_0000)
        if let ring {
            lay(ring, Self.buffer + 0x8_0000, status: 31, control: 1 << 10 | 1 << 5)
        } else {
            enqueue(bulkOutRing, Self.buffer + 0x8_0000, status: 31, control: 1 << 10 | 1 << 5)
        }
        set(0x2000 + UInt64(slot) * 4, 4)
        return nextEventWithin()
    }

    // One IN TD of a TRB of `length` bytes: a Command Status Wrapper, or a command's data.
    func receive(_ slot: UInt32, _ ring: LinearRing, length: UInt32) -> TRB? {
        lay(ring, Self.buffer + 0x8_0000, status: length, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        return nextEventWithin()
    }

    // A Bulk-Only READ(10) of 2 MiB moves in two parts of 1 MiB. While the second is read from the disc, the guest
    // rewrites the TRB that holds byte 1 MiB to an address whose part past 1 MiB wraps past 2^64.
    @Test(.timeLimit(.minutes(1))) func aBufferAddressThatWrapsEndsTheTDWithATRBError() throws {
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-xhci-\(UUID().uuidString).iso")
        defer { try? FileManager.default.removeItem(at: image) }
        try Data(count: 2 << 20).write(to: image)
        let disc = HeldDisc()
        let drive = try OpticalDrive(image: image, serial: "0123456789AB", readImage: disc.read)
        let fixture = XHCITests(onItsOwnQueue: false, fourth: USBMassStorage(drive: drive, serial: "0123456789AB"))
        defer {
            disc.gate.signal()
            fixture.controller.stop()
        }
        fixture.start()
        let ring = LinearRing(base: Self.base + 0x3_0000)
        let slot = try fixture.configureBulk(port: 4, inRing: ring.base)
        fixture.controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(fixture.nextEvent()?.status == 1 << 24)
        // Two TEST UNIT READYs take the unit attentions of the drive's reset.
        for tag in UInt32(1)...2 {
            #expect(fixture.sendCommand(slot, [0, 0, 0, 0, 0, 0], expecting: 0, tag: tag)?.status == 1 << 24)
            #expect(fixture.receive(slot, ring, length: 13)?.status == 1 << 24)
        }

        #expect(
            fixture.sendCommand(slot, [0x28, 0, 0, 0, 0, 0, 0, 0x04, 0, 0], expecting: 2 << 20, tag: 3)?.status
                == 1 << 24)
        // 22 TRBs of 96 KiB but the last; the eleventh holds bytes 960 KiB to 1056 KiB.
        let trbs = (0..<22).map { $0 < 21 ? UInt32(0x1_8000) : UInt32(2 << 20) - 21 * 0x1_8000 }
        let eleventh = ring.base + UInt64(ring.index + 10) * 16
        for (index, length) in trbs.enumerated() {
            let last = index == trbs.count - 1
            fixture.lay(ring, Self.buffer, status: length, control: 1 << 10 | (last ? 1 << 5 : 1 << 4) | 1 << 2)
        }
        fixture.set(0x2000 + UInt64(slot) * 4, 3)
        #expect(fixture.eventually { disc.held.withLock { $0 } }, "the second part waits for the disc")
        fixture.memory.store(UInt64(0xFFFF_FFFF_FFFF_F000), at: eleventh)
        disc.gate.signal()
        let failed = try #require(fixture.nextEventWithin())
        #expect(failed.status >> 24 == 5, "TRB Error")
        #expect(failed.parameter == eleventh)

        // The controller goes on, and so does the device: its status, then an INQUIRY.
        #expect(fixture.receive(slot, ring, length: 13)?.status == 1 << 24)
        #expect(fixture.sendCommand(slot, [0x12, 0, 0, 0, 36, 0], expecting: 36, tag: 4)?.status == 1 << 24)
        #expect(fixture.receive(slot, ring, length: 36)?.status == 1 << 24)
        #expect(fixture.memory.read(Self.buffer + 0x8_0000, count: 1) == Data([0x05]))
        #expect(fixture.receive(slot, ring, length: 13)?.status == 1 << 24)
        #expect(fixture.memory.read(Self.buffer + 0x8_0000 + 12, count: 1) == Data([0]), "passed")
    }

    // A device context base array entry, or the array's own address, near 2^64.
    @Test func anOutputContextOutsideMemoryIsRefused() throws {
        start()
        set(0x440, 1 << 4 | 1 << 9)
        #expect(nextEvent()?.parameter == 1 << 24)
        let slot = try #require(command(9)).control >> 24
        prepareAddress(port: 1, speed: 1, packetSize: 8)
        memory.store(UInt64(0xFFFF_FFFF_FFFF_FFE0), at: Self.contexts + UInt64(slot) * 8)
        #expect(command(11, parameter: Self.inputContext, slot: slot).map { $0.status >> 24 } == 17)

        for _ in 0..<15 {
            #expect(command(9)?.status == 1 << 24)
        }
        set(0x40 + 0x30, 0xFFFF_FFFF_FFFF_FFC0, width: 8)
        #expect(command(11, parameter: Self.inputContext, slot: 16).map { $0.status >> 24 } == 17)

        set(0x40 + 0x30, Self.contexts, width: 8)
        memory.store(Self.output, at: Self.contexts + UInt64(slot) * 8)
        #expect(command(11, parameter: Self.inputContext, slot: slot)?.status == 1 << 24)
    }

    // Event ring segments near 2^64: the controller posts nothing, as with no ring, until a valid one comes.
    @Test func anEventRingSegmentOutsideMemoryIsRefused() {
        start()
        memory.store(UInt64(0xFFFF_FFFF_FFFF_FFC0), at: Self.segmentTable)
        set(0x1030, Self.segmentTable, width: 8)
        for _ in 0..<8 {
            enqueue(commandRing, 0, control: 23 << 10)
        }
        set(0x2000, 0)
        set(0x440, 1 << 4 | 1 << 9)
        #expect(nextEvent() == nil)
        #expect(register(0x44) & 1 << 4 != 0, "the port's change shows in USBSTS")

        memory.store(Self.events, at: Self.segmentTable)
        set(0x1030, Self.segmentTable, width: 8)
        restart(eventRing)
        set(0x1038, Self.events | 0b1000, width: 8)
        #expect(command(23)?.status == 1 << 24)
    }

    // A TD that never ends, a loop of chained TRBs, and one of 2^16 + 1 TRBs: each doorbell stops at the limit and
    // moves none of it.
    @Test(.timeLimit(.minutes(1))) func aLoopOfChainedTRBsStopsAtTheLimit() throws {
        start()
        let slot = try configureLoopback()
        let loop = LinearRing(base: Self.base + 0x2_0000)
        for _ in 0..<256 {
            lay(loop, Self.buffer, status: 8, control: 1 << 10 | 1 << 4)
        }
        lay(loop, loop.base, status: 0, control: 6 << 10)
        #expect(stopEndpoint(slot: slot, 4, suspend: false).count == 2)
        #expect(command(16, parameter: loop.base | 1, slot: slot, flags: 4 << 16)?.status == 1 << 24)
        let clock = ContinuousClock()
        let started = clock.now
        set(0x2000 + UInt64(slot) * 4, 4)
        #expect(clock.now - started < .seconds(1))
        #expect(memory.load(UInt32.self, at: Self.output + 0x20 * 4).map { $0 & 0b111 } == 1, "running")
        #expect(command(23)?.status == 1 << 24)

        let large = XHCITests(onItsOwnQueue: false, memorySize: 4 << 20)
        large.start()
        let bulk = try large.configureLoopback()
        let across = LinearRing(base: Self.base + (1 << 20))
        for index in 0...(1 << 16) {
            large.lay(across, Self.buffer, status: 8, control: 1 << 10 | (index == 1 << 16 ? 1 << 5 : 1 << 4))
        }
        #expect(large.stopEndpoint(slot: bulk, 4, suspend: false).count == 2)
        #expect(large.command(16, parameter: across.base | 1, slot: bulk, flags: 4 << 16)?.status == 1 << 24)
        let again = clock.now
        large.set(0x2000 + UInt64(bulk) * 4, 4)
        #expect(clock.now - again < .seconds(1))
        #expect(large.nextEvent() == nil, "no transfer")
        #expect(large.memory.load(UInt32.self, at: Self.output + 0x20 * 4).map { $0 & 0b111 } == 1, "running")
        #expect(large.command(23)?.status == 1 << 24)
    }

    // A TD behind 65,534 Link TRBs on a ring that loops back to them: the doorbell's 2^16 TRBs reach that TD once,
    // since the Links count among them.
    @Test(.timeLimit(.minutes(1))) func linkTRBsCountAgainstTheDoorbell() throws {
        let large = XHCITests(onItsOwnQueue: false, memorySize: 4 << 20)
        large.start()
        let slot = try large.configureLoopback()
        let chain = LinearRing(base: Self.base + (1 << 20))
        for _ in 0..<(1 << 16) - 2 {
            large.lay(chain, chain.next + 16, status: 0, control: 6 << 10)
        }
        let normal = chain.next
        large.lay(chain, Self.buffer, status: 8, control: 1 << 10 | 1 << 5)
        large.lay(chain, chain.base, status: 0, control: 6 << 10)
        #expect(large.stopEndpoint(slot: slot, 4, suspend: false).count == 2)
        #expect(large.command(16, parameter: chain.base | 1, slot: slot, flags: 4 << 16)?.status == 1 << 24)
        let clock = ContinuousClock()
        let started = clock.now
        large.set(0x2000 + UInt64(slot) * 4, 4)
        #expect(clock.now - started < .seconds(1))
        let events = large.events()
        #expect(events.map(\.parameter) == [normal])
        #expect(events.map(\.status) == [1 << 24])
        #expect(large.loopback.held.withLock { $0.count } == 8)
        #expect(large.command(23)?.status == 1 << 24)
    }

    // A control OUT TD whose data stage is longer than its wLength: the device gets wLength bytes, and the controller
    // reads no more of guest memory than that.
    @Test func aControlDataStageGivesTheDeviceAtMostItsLength() throws {
        start()
        _ = try configureLoopback()
        memory.write(Data([1, 2, 3, 4, 5, 6, 7, 8, 9]), at: Self.buffer)
        let packet: UInt64 = 0x40 | 0x01 << 8 | 8 << 48
        enqueue(controlRing, packet, status: 8, control: 2 << 10 | 1 << 6 | 2 << 16)
        for index in 0..<12 {
            enqueue(controlRing, Self.buffer, status: 0x1_FFFF, control: (index == 0 ? 3 : 1) << 10 | 1 << 4)
        }
        enqueue(controlRing, 0, control: 4 << 10 | 1 << 5 | 1 << 16)
        set(0x2000 + 4, 1)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(loopback.controlData.withLock { $0 } == [Data([1, 2, 3, 4, 5, 6, 7, 8])])
    }

    // An IN buffer past the end of RAM, on the default control endpoint and on a bulk endpoint; the next TD of each
    // completes.
    @Test func anInBufferOutsideMemoryEndsTheTDWithATRBError() throws {
        start()
        _ = try addressKeyboard()
        let outside = Self.base + (1 << 20)
        let descriptor = USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18)
        controlTransfer(descriptor, length: 18, buffer: outside)
        #expect(nextEvent().map { $0.status >> 24 } == 5, "TRB Error")
        controlTransfer(descriptor, length: 18)
        #expect(nextEvent()?.status == 1 << 24)
        #expect(memory.read(Self.buffer, count: 2) == Data([18, 1]))

        let slot = try configureLoopback()
        loopback.held.withLock { $0 = Data([1, 2, 3]) }
        enqueue(bulkInRing, outside, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        let failed = try #require(nextEvent())
        #expect(failed.status >> 24 == 5, "TRB Error")
        #expect(failed.parameter == Self.bulkIn)
        loopback.held.withLock { $0 = Data([4, 5, 6]) }
        enqueue(bulkInRing, Self.buffer, status: 8, control: 1 << 10 | 1 << 5 | 1 << 2)
        set(0x2000 + UInt64(slot) * 4, 3)
        let short = try #require(nextEvent())
        #expect(short.status == 13 << 24 | 5, "a short packet")
        #expect(memory.read(Self.buffer, count: 3) == Data([4, 5, 6]))
    }

    // A Bulk-Only command whose 1 MiB of OUT data comes in a TD of more than 1 MiB: the device takes the first part
    // and holds the second until the host reads its status. Meanwhile the guest rewrites the TRB that holds byte 1 MiB
    // to an address whose part past 1 MiB wraps past 2^64.
    @Test(.timeLimit(.minutes(1))) func anOutBufferAddressThatWrapsEndsTheTDWithATRBError() throws {
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-xhci-\(UUID().uuidString).iso")
        defer { try? FileManager.default.removeItem(at: image) }
        try Data(count: 1 << 20).write(to: image)
        let drive = try OpticalDrive(image: image, serial: "0123456789AB")
        let fixture = XHCITests(onItsOwnQueue: false, fourth: USBMassStorage(drive: drive, serial: "0123456789AB"))
        defer { fixture.controller.stop() }
        fixture.start()
        let (inRing, outRing) = (LinearRing(base: Self.base + 0x3_0000), LinearRing(base: Self.base + 0x4_0000))
        let slot = try fixture.configureBulk(port: 4, inRing: inRing.base, outRing: outRing.base)
        fixture.controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(fixture.nextEvent()?.status == 1 << 24)
        for tag in UInt32(1)...2 {
            #expect(
                fixture.sendCommand(slot, [0, 0, 0, 0, 0, 0], expecting: 0, tag: tag, ring: outRing)?.status == 1 << 24)
            #expect(fixture.receive(slot, inRing, length: 13)?.status == 1 << 24)
        }

        // A TEST UNIT READY the host follows with 1 MiB, which the device takes and drops.
        #expect(
            fixture.sendCommand(slot, [0, 0, 0, 0, 0, 0], expecting: 1 << 20, tag: 3, out: true, ring: outRing)?
                .status == 1 << 24)
        // 22 TRBs of 96 KiB; the eleventh holds bytes 960 KiB to 1056 KiB.
        let eleventh = outRing.next + 10 * 16
        for index in 0..<22 {
            fixture.lay(outRing, Self.buffer, status: 0x1_8000, control: 1 << 10 | (index == 21 ? 1 << 5 : 1 << 4))
        }
        fixture.set(0x2000 + UInt64(slot) * 4, 4)
        #expect(fixture.nextEvent() == nil, "the second part waits for the status")
        fixture.memory.store(UInt64(0xFFFF_FFFF_FFFF_F000), at: eleventh)
        #expect(fixture.receive(slot, inRing, length: 13)?.status == 1 << 24)
        let failed = try #require(fixture.nextEventWithin())
        #expect(failed.status >> 24 == 5, "TRB Error")
        #expect(failed.parameter == eleventh)

        // The controller goes on, and so does the device.
        #expect(
            fixture.sendCommand(slot, [0x12, 0, 0, 0, 36, 0], expecting: 36, tag: 4, ring: outRing)?.status == 1 << 24)
        #expect(fixture.receive(slot, inRing, length: 36)?.status == 1 << 24)
        #expect(fixture.memory.read(Self.buffer + 0x8_0000, count: 1) == Data([0x05]))
        #expect(fixture.receive(slot, inRing, length: 13)?.status == 1 << 24)
        #expect(fixture.memory.read(Self.buffer + 0x8_0000 + 12, count: 1) == Data([0]), "passed")
    }
}
