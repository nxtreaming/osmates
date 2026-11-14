import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Isochronous transfers, MFINDEX and the bounds against the guest (ADR-0099), with a scripted device on port 9 whose
// declared endpoints the test sets.
extension XHCITests {
    final class Isochronous: USBIsochronousDevice, USBBuiltInDevice, Sendable {
        let speed = USBSpeed.high
        let endpoints = Mutex<[UInt8: USBIsochronousEndpoint]>([:])
        let played = Mutex<[Data]>([])
        let recorded = Mutex(Data(repeating: 0x5A, count: 98))
        let missed = Mutex(0)

        func connect(wake: @escaping @Sendable () -> Void) {}
        func reset() {}
        func control(_ setup: USBSetup, data: Data) -> Data? { Data() }
        func transferIn(endpoint: Int, length: Int) -> USBTransfer { .stalled }
        func transferOut(endpoint: Int, data: Data) -> USBTransfer { .stalled }
        func capture() -> DeviceState { .stateless }
        func restore(_ state: DeviceState) throws {}
        func isochronousEndpoints() -> [UInt8: USBIsochronousEndpoint] { endpoints.withLock { $0 } }
        func prepare() {}
        // What the next packets of an endpoint get instead of their data, as a device of the Mac's gives them.
        let outcomes = Mutex<[UInt8: [USBIsochronousResult]]>([:])

        func isochronousOut(endpoint: UInt8, data: Data) -> USBIsochronousResult {
            if let outcome = next(endpoint) { return outcome }
            played.withLock { $0.append(data) }
            return .moved(Data())
        }

        func isochronousIn(endpoint: UInt8, maximum: Int) -> USBIsochronousResult {
            if let outcome = next(endpoint) { return outcome }
            return .moved(endpoint == 0x81 ? Data([0, 0, 0x30, 0]) : recorded.withLock { Data($0.prefix(maximum)) })
        }

        private func next(_ endpoint: UInt8) -> USBIsochronousResult? {
            outcomes.withLock { outcomes in
                guard var queued = outcomes[endpoint], !queued.isEmpty else { return nil }
                defer { outcomes[endpoint] = queued }
                return queued.removeFirst()
            }
        }

        func missedService(endpoint: UInt8, count: Int) { missed.withLock { $0 += count } }

        func declare(_ addresses: [UInt8], interval: Int = 8) {
            let sizes: [UInt8: Int] = [0x01: 196, 0x81: 4, 0x82: 98]
            endpoints.withLock { endpoints in
                endpoints = Dictionary(
                    uniqueKeysWithValues: addresses.map {
                        ($0, USBIsochronousEndpoint(interval: interval, packetSize: sizes[$0] ?? 196))
                    })
            }
        }
    }

    static let isochronousOutDCI: UInt32 = 2
    static let feedbackDCI: UInt32 = 3
    static let isochronousInDCI: UInt32 = 5

    // Microframes since Run/Stop, which `start` sets at the clock's 100 s.
    var microframe: Int64 {
        XHCIController.microframes(in: clock.now.withLock { $0 } - .seconds(100))
    }

    func advance(microframes: Int64) {
        advance(.microseconds(microframes * 125))
    }

    // The audio device's endpoints as Windows configures them: 0x01 isochronous OUT, 0x81 and 0x82 isochronous IN,
    // each 2^Interval microframes with its Max ESIT Payload.
    func configureIsochronous(
        port: UInt32 = 9, interval: UInt32 = 3, rings: [(dci: UInt32, ring: Ring)]? = nil
    ) throws -> UInt32 {
        let slot = try address(port: port, speed: 3, packetSize: 64)
        let endpoints =
            rings ?? [
                (Self.isochronousOutDCI, isochronousOutRing), (Self.feedbackDCI, feedbackRing),
                (Self.isochronousInDCI, isochronousInRing),
            ]
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(endpoints.reduce(UInt32(1)) { $0 | 1 << $1.dci }, at: Self.inputContext + 4)
        memory.store(UInt32(5 << 27 | 3 << 20), at: Self.inputContext + 0x20)
        for (dci, ring) in endpoints {
            let context = Self.inputContext + 0x20 * UInt64(dci + 1)
            let type: UInt32 = dci % 2 == 1 ? 5 : 1
            let payload: UInt32 = dci == Self.isochronousOutDCI ? 196 : dci == Self.feedbackDCI ? 4 : 98
            memory.store(UInt32(interval << 16), at: context)
            memory.store(UInt32(type << 3 | payload << 16), at: context + 4)
            memory.store(ring.base | 1, at: context + 8)
            memory.store(UInt32(payload << 16 | payload), at: context + 16)
        }
        let configured = try #require(command(12, parameter: Self.inputContext, slot: slot))
        #expect(configured.status >> 24 == 1)
        return slot
    }

    // An Isoch TRB: SIA, or the frame it names, with IOC unless asked otherwise.
    func queueIsochronous(
        _ ring: Ring, length: UInt32 = 196, frame: Int? = nil, ioc: Bool = true, isp: Bool = false, chain: Bool = false,
        buffer: UInt64 = Self.packets
    ) {
        let start = frame.map { UInt32($0 & 0x7FF) << 20 } ?? TRB.startASAP
        let flags = (ioc ? 1 << 5 : 0) | (isp ? 1 << 2 : 0) | (chain ? 1 << 4 : 0)
        enqueue(ring, buffer, status: length, control: 5 << 10 | UInt32(flags) | start)
    }

    func ring(slot: UInt32, _ dci: UInt32) {
        set(0x2000 + UInt64(slot) * 4, UInt64(dci))
    }

    // The test's scheduler: one wake, as the thread would make at the guest's time now.
    @discardableResult
    func serviceIsochronous() -> Duration? {
        controller.serviceIsochronous()
    }

    var playedPackets: Int {
        isochronous.played.withLock { $0.count }
    }

    static func code(_ event: TRB) -> UInt32 {
        event.status >> 24
    }

    // The endpoint's TDs judged and not yet moved, as a save keeps them.
    func judged(slot: UInt32, _ dci: UInt32) throws -> Int {
        guard case .xhci(let state) = try controller.capture() else { throw XHCITestFailure.notAController }
        let endpoint = state.slots.first { $0.id == Int(slot) }?.endpoints.first { $0.number == Int(dci) }
        return try #require(endpoint?.isochronous).judged.count
    }

    // The state of the endpoint's context in the output context all slots share here.
    func endpointState(_ dci: UInt32) -> UInt32? {
        memory.load(UInt32.self, at: Self.output + 0x20 * UInt64(dci)).map { $0 & 0b111 }
    }

    // MARK: - Ports, IST and MFINDEX

    @Test func reportsItsPortsAndIST() {
        #expect(register(0x04) >> 24 == 28)
        #expect(register(0x04) & 0xFF == 32, "device slots")
        #expect(register(0x28) == 0x1401)
        #expect(register(0x4C0) & 1 == 1, "the sound device on port 9")
        #expect(register(0x4C0) >> 10 & 0xF == 3, "at high speed")
        #expect(register(0x4D0) & 1 == 1, "the mouse on port 10")
        #expect(register(0x4D0) >> 10 & 0xF == 1, "at full speed")
        #expect(register(0x08) & 0xF == 0b1010, "IST of two frames")
    }

    @Test func keepsDiscsOnPortsFourToEightAndTheMouseOnTen() throws {
        let discs: [any USBDevice] = (0..<5).map { _ in Loopback() }
        let ports = try XHCIController.ports(
            fixed: [input.keyboard, input.tablet, loopback], discs: discs, trailing: [isochronous, input.mouse])
        #expect(ports.count == XHCIController.builtInPortCount)
        for (index, disc) in discs.enumerated() {
            #expect(ports[3 + index].map { $0 === disc } == true)
        }
        #expect(ports[8].map { $0 === isochronous } == true)
        #expect(ports[9].map { $0 === input.mouse } == true)
        #expect(throws: (any Error).self) {
            try XHCIController.ports(
                fixed: [input.keyboard, input.tablet, loopback], discs: discs + [Loopback()],
                trailing: [isochronous, input.mouse])
        }
    }

    @Test func trailingDevicesTakePortsNineAndTen() throws {
        let ports = try XHCIController.ports(
            fixed: [input.keyboard, input.tablet, loopback], discs: [Loopback()], trailing: [isochronous, input.mouse])
        #expect(ports.count == 10)
        #expect(ports[3] != nil && ports[4...7].allSatisfy { $0 == nil })
        #expect(ports[8].map { $0 === isochronous } == true && ports[9].map { $0 === input.mouse } == true)
    }

    // A save from the nine ports before the mouse, or with the mouse elsewhere, is another machine's.
    @Test func savedStateOfAnotherPortCountIsRefused() throws {
        start()
        guard case .xhci(let state) = try controller.capture() else { throw XHCITestFailure.notAController }
        var nine = state
        nine.ports.removeLast()
        nine.suspendedAt.removeLast()
        nine.owners.removeLast()
        nine.devices.removeLast()
        var moved = state
        moved.devices.swapAt(8, 9)
        for saved in [nine, moved] {
            let restored = XHCIController(
                memory: memory,
                devices: [input.keyboard, input.tablet, loopback, nil, nil, nil, nil, nil, isochronous, input.mouse],
                interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { [clock] in clock.now.withLock { $0 } },
                after: { _, _ in }, isochronousThread: false)
            #expect(throws: (any Error).self) { try restored.restore(.xhci(saved)) }
        }
    }

    @Test func followsTheGuestClock() {
        start()
        let first = register(0x1000)
        advance(.milliseconds(1))
        #expect(register(0x1000) == first + 8)
        // A hold freezes the guest's counter, and MFINDEX with it.
        #expect(register(0x1000) == first + 8)
        advance(.microseconds(250))
        #expect(register(0x1000) == first + 10)
    }

    // One wrap event a wrap with Run/Stop and EWE, none without EWE or while the controller is quiesced.
    @Test func postsAWrapEventEachWrapWithEWE() {
        start()
        advance(.milliseconds(4096))
        checks.fire()
        #expect(events().isEmpty)
        set(0x40, 0b101 | 1 << 10)
        advance(.milliseconds(2048))
        checks.fire()
        #expect(events().map(\.kind) == [.mfindexWrap])
        advance(.milliseconds(2048))
        checks.fire()
        #expect(events().map(\.kind) == [.mfindexWrap])
        controller.quiesce()
        advance(.milliseconds(2048))
        checks.fire()
        #expect(events().isEmpty)
        controller.resume()
        #expect(events().map(\.kind) == [.mfindexWrap])
    }

    // A check that runs after host time while the guest's counter moved only part way waits for the rest.
    @Test func postsTheWrapOnlyAtTheWrap() {
        start()
        set(0x40, 0b101 | 1 << 10)
        advance(.milliseconds(1000))
        checks.fire()
        #expect(events().isEmpty)
        #expect(checks.delays == [.milliseconds(1048)])
        advance(.milliseconds(1048))
        checks.fire()
        #expect(events().map(\.kind) == [.mfindexWrap])
    }

    // A wrap while events wait for room passes unposted, and its check comes back at the next wrap, not at once.
    @Test func aWrapWhileEventsBackUpWaitsForTheNext() {
        start()
        set(0x40, 0b101 | 1 << 10)
        // Fifteen No Op commands, whose events fill the ring of 16.
        for _ in 0..<15 {
            enqueue(commandRing, 0, control: 23 << 10)
        }
        set(0x2000, 0)
        advance(.milliseconds(2048))
        checks.fire()
        #expect(checks.delays == [.milliseconds(2048)])
        let read = events()
        #expect(read.count == 15)
        #expect(!read.contains { $0.kind == .mfindexWrap })
        advance(.milliseconds(2048))
        checks.fire()
        #expect(events().map(\.kind) == [.mfindexWrap])
    }

    @Test func restoresMFINDEXFromTheGuestsCounter() throws {
        start()
        advance(.milliseconds(3))
        let saved = try controller.capture()
        guard case .xhci(let state) = saved else { throw XHCITestFailure.notAController }
        #expect(state.started == .seconds(100))
        let restored = XHCIController(
            memory: memory,
            devices: [input.keyboard, input.tablet, loopback, nil, nil, nil, nil, nil, isochronous, input.mouse],
            interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { [clock] in clock.now.withLock { $0 } },
            after: { _, _ in }, isochronousThread: false)
        try restored.restore(saved)
        #expect(restored.readBAR(0, at: 0x1000, width: 4) == 24)
    }

    // MARK: - Bounds against the guest

    // An Isoch TD on the keyboard's interrupt endpoint, and on 0x82 while its interface is at alternate 0: TRB Error,
    // and nothing waits for the scheduler.
    @Test func servesIsochronousOnlyWhereTheDeviceDeclares() throws {
        start()
        let keyboard = try address(port: 1, speed: 1, packetSize: 8)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(0b1001), at: Self.inputContext + 4)
        memory.store(UInt32(3 << 27 | 1 << 20), at: Self.inputContext + 0x20)
        let context = Self.inputContext + 0x20 * 4
        memory.store(UInt32(3 << 16), at: context)
        memory.store(UInt32(5 << 3 | 8 << 16), at: context + 4)
        memory.store(Self.interrupt | 1, at: context + 8)
        #expect(try #require(command(12, parameter: Self.inputContext, slot: keyboard)).status >> 24 == 1)
        queueIsochronous(interruptRing, length: 8)
        ring(slot: keyboard, 3)
        #expect(nextEvent().map(Self.code) == 5)
        #expect(serviceIsochronous() == nil)

        let sound = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousInRing, length: 98)
        ring(slot: sound, Self.isochronousInDCI)
        #expect(nextEvent().map(Self.code) == 5)
        #expect(serviceIsochronous() == nil)
        #expect(playedPackets == 0)
    }

    // An Interval of 0 in the context still moves one packet a millisecond, as the descriptor's bInterval says.
    @Test func usesTheDescriptorsIntervalAtLeast() throws {
        start()
        let slot = try configureIsochronous(interval: 0)
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing, ioc: false)
        queueIsochronous(isochronousOutRing, ioc: false)
        ring(slot: slot, Self.isochronousOutDCI)
        let first = try #require(serviceIsochronous())
        advance(first - clock.now.withLock { $0 })
        serviceIsochronous()
        #expect(playedPackets == 1)
        advance(microframes: 7)
        serviceIsochronous()
        #expect(playedPackets == 1)
        advance(microframes: 1)
        serviceIsochronous()
        #expect(playedPackets == 2)
    }

    // A second Address Device on port 9 moves the port to the new slot: the old slot's TD ends with USB Transaction
    // Error, and the scheduler serves the new slot only.
    @Test func movesAPortToItsNewestSlot() throws {
        start()
        let old = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        // The driver clears the first reset's change, as it does before it resets the port again.
        set(portRegister(9), 1 << 21 | 1 << 9)
        let newer = try configureIsochronous(rings: [(Self.isochronousOutDCI, Ring(base: Self.bulkOut))])
        #expect(newer != old)
        queueIsochronous(isochronousOutRing)
        queueIsochronous(isochronousOutRing)
        ring(slot: old, Self.isochronousOutDCI)
        let ended = events()
        #expect(ended.map(Self.code) == [4, 4])
        #expect(ended.allSatisfy { $0.control >> 24 == old })
        // Isochronous endpoints never halt: each TD ends and the endpoint goes on to the next.
        #expect(endpointState(Self.isochronousOutDCI) == 1, "Running")
        advance(.milliseconds(5))
        #expect(serviceIsochronous() == nil)
        #expect(playedPackets == 0)
    }

    // Nine chained TRBs: TRB Error and the endpoint in Error, until Set TR Dequeue Pointer runs it again.
    @Test func capsTRBsPerIsochronousTD() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        let first = isochronousOutRing.base
        queueIsochronous(isochronousOutRing, length: 0, ioc: false, chain: true)
        for index in 1..<9 {
            enqueue(isochronousOutRing, Self.packets, status: 0, control: 1 << 10 | (index < 8 ? 1 << 4 : 1 << 5))
        }
        ring(slot: slot, Self.isochronousOutDCI)
        let failed = try #require(nextEvent())
        #expect(Self.code(failed) == 5 && failed.parameter == first)
        let context = try #require(memory.load(UInt32.self, at: Self.output + 0x20 * UInt64(Self.isochronousOutDCI)))
        #expect(context & 0b111 == 4, "Error")
        let next = isochronousOutRing.base + UInt64(isochronousOutRing.index) * 16
        let moved = try #require(command(16, parameter: next | 1, slot: slot, flags: Self.isochronousOutDCI << 16))
        #expect(moved.status >> 24 == 1)
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(5))
        serviceIsochronous()
        #expect(playedPackets == 1)
    }

    // A TD of 1 MiB on a 196-byte endpoint: TRB Error, and nothing of it is read or played.
    @Test func capsAnIsochronousTD() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing, length: 0x1_0000, ioc: false, chain: true)
        for index in 1..<8 {
            enqueue(isochronousOutRing, 0, status: 0x1_FFFF, control: 1 << 10 | (index < 7 ? 1 << 4 : 1 << 5))
        }
        ring(slot: slot, Self.isochronousOutDCI)
        #expect(nextEvent().map(Self.code) == 5)
        advance(.milliseconds(5))
        serviceIsochronous()
        #expect(playedPackets == 0)
    }

    // An endpoint holds at most 896 judged TDs; once one moves the next doorbell judges one more, and a saved state with
    // 897 is refused.
    @Test func holdsAtMost896JudgedTDs() throws {
        start()
        let big = Ring(base: Self.isochronousOut, size: 1024)
        let slot = try configureIsochronous(rings: [(Self.isochronousOutDCI, big)])
        isochronous.declare([0x01, 0x81])
        for _ in 0..<1000 {
            queueIsochronous(big, ioc: false)
        }
        ring(slot: slot, Self.isochronousOutDCI)
        #expect(try judged(slot: slot, Self.isochronousOutDCI) == 896)
        let first = try #require(serviceIsochronous())
        advance(first - clock.now.withLock { $0 })
        serviceIsochronous()
        #expect(playedPackets == 1)
        #expect(try judged(slot: slot, Self.isochronousOutDCI) == 895)
        ring(slot: slot, Self.isochronousOutDCI)
        #expect(try judged(slot: slot, Self.isochronousOutDCI) == 896)

        controller.quiesce()
        guard case .xhci(var state) = try controller.capture() else { throw XHCITestFailure.notAController }
        let slotIndex = try #require(state.slots.firstIndex { $0.id == Int(slot) })
        let endpointIndex = try #require(
            state.slots[slotIndex].endpoints.firstIndex { $0.number == Int(Self.isochronousOutDCI) })
        state.slots[slotIndex].endpoints[endpointIndex].isochronous?.judged.append(.missed)
        let restored = XHCIController(
            memory: memory,
            devices: [input.keyboard, input.tablet, loopback, nil, nil, nil, nil, nil, isochronous, input.mouse],
            interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { [clock] in clock.now.withLock { $0 } },
            after: { _, _ in }, isochronousThread: false)
        #expect(throws: (any Error).self) { try restored.restore(.xhci(state)) }
    }

    // A context whose Max ESIT Payload software left zero, with the largest packet, burst and Mult: its payload stays in
    // the 24 bits a restore takes, so the guest's own save restores.
    @Test func restoresAnEndpointWhosePayloadSoftwareLeftZero() throws {
        start()
        let slot = try address(port: 9, speed: 3, packetSize: 64)
        memory.store(UInt32(0), at: Self.inputContext)
        memory.store(UInt32(1 | 1 << Self.isochronousOutDCI), at: Self.inputContext + 4)
        memory.store(UInt32(2 << 27 | 3 << 20), at: Self.inputContext + 0x20)
        let context = Self.inputContext + 0x20 * UInt64(Self.isochronousOutDCI + 1)
        memory.store(UInt32(3 << 8 | 3 << 16), at: context)
        memory.store(UInt32(1 << 3 | 0xFF << 8 | 0xFFFF << 16), at: context + 4)
        memory.store(isochronousOutRing.base | 1, at: context + 8)
        memory.store(UInt32(0), at: context + 16)
        #expect(try #require(command(12, parameter: Self.inputContext, slot: slot)).status >> 24 == 1)
        controller.quiesce()
        let saved = try controller.capture()
        let restored = XHCIController(
            memory: memory,
            devices: [input.keyboard, input.tablet, loopback, nil, nil, nil, nil, nil, isochronous, input.mouse],
            interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { [clock] in clock.now.withLock { $0 } },
            after: { _, _ in }, isochronousThread: false)
        try restored.restore(saved)
    }

    // Behind 1100 Link TRBs on 0x81, a TD written after its doorbell: a wake fetches at most 1024 TRBs to judge, Link
    // TRBs among them and for every endpoint together, so only the next doorbell reaches it; 0x01 streams on. A TD on
    // 0x82, which the device does not declare, waits for its doorbell too.
    @Test func linkTRBsCountAgainstTheWake() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        let chain = LinearRing(base: Self.isochronousFeedback)
        for _ in 0..<1100 {
            lay(chain, chain.next + 16, status: 0, control: 6 << 10)
        }
        ring(slot: slot, Self.feedbackDCI)
        let feedbackTD = chain.next
        lay(chain, Self.packets + 0x200, status: 4, control: 5 << 10 | 1 << 5 | TRB.startASAP)
        queueIsochronous(isochronousInRing, length: 98)
        for _ in 0..<3 {
            queueIsochronous(isochronousOutRing)
        }
        ring(slot: slot, Self.isochronousOutDCI)
        for _ in 0..<8 {
            advance(.milliseconds(1))
            serviceIsochronous()
        }
        #expect(playedPackets == 3)
        let streamed = events()
        #expect(streamed.map(Self.code) == [1, 1, 1, 14])
        #expect(streamed.allSatisfy { $0.control >> 16 & 0x1F == Self.isochronousOutDCI })
        #expect(endpointState(Self.isochronousInDCI) == 1, "Running")

        ring(slot: slot, Self.feedbackDCI)
        advance(.milliseconds(5))
        serviceIsochronous()
        let feedback = try #require(nextEvent())
        #expect(Self.code(feedback) == 1 && feedback.parameter == feedbackTD)
        #expect(memory.read(Self.packets + 0x200, count: 4) == Data([0, 0, 0x30, 0]))
    }

    // Software set another alternate after it rang: when its time comes the TD at the head ends with TRB Error, the
    // endpoint goes to Error, and nothing plays.
    @Test func failsATDWhoseEndpointWentAwaySinceItRang() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        isochronous.declare([])
        advance(.milliseconds(5))
        serviceIsochronous()
        let failed = try #require(nextEvent())
        #expect(Self.code(failed) == 5 && failed.parameter == isochronousOutRing.base)
        #expect(endpointState(Self.isochronousOutDCI) == 4, "Error")
        #expect(playedPackets == 0)
    }

    // 5000 due TDs of two TRBs: each wake moves at most 1024 TRBs, the rest at once after, all in order.
    @Test func boundsEachWake() throws {
        start()
        let big = Ring(base: Self.isochronousOut, size: 4096)
        let slot = try configureIsochronous(rings: [(Self.isochronousOutDCI, big)])
        isochronous.declare([0x01, 0x81])
        // Two TRBs a TD: 2047 TDs fill the ring before the Link TRB.
        let count = 2047
        for index in 0..<count {
            memory.store(UInt32(index), at: Self.packets + UInt64(index) * 4)
            queueIsochronous(big, length: 2, ioc: false, chain: true, buffer: Self.packets + UInt64(index) * 4)
            enqueue(big, Self.packets + UInt64(index) * 4 + 2, status: 2, control: 1 << 10)
        }
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.seconds(10))
        let next = serviceIsochronous()
        #expect(playedPackets == 512)
        #expect(next == clock.now.withLock { $0 })
        while playedPackets < count, serviceIsochronous() != nil {}
        let played = isochronous.played.withLock { $0 }
        #expect(played.count == count)
        #expect(
            played.enumerated().allSatisfy { index, data in data == withUnsafeBytes(of: UInt32(index)) { Data($0) } })
    }

    // While events wait for room nothing is served and no wrap goes out; once the driver reads them, each endpoint
    // skips the intervals that passed with one Missed Service.
    @Test func holdsIsochronousServiceWhileEventsBackUp() throws {
        start()
        set(0x40, 0b101 | 1 << 10)
        let big = Ring(base: Self.isochronousOut, size: 1024)
        let slot = try configureIsochronous(rings: [(Self.isochronousOutDCI, big)])
        isochronous.declare([0x01, 0x81])
        for _ in 0..<900 {
            queueIsochronous(big)
        }
        ring(slot: slot, Self.isochronousOutDCI)
        // The driver reads no event from here on.
        var served: [Int] = []
        for _ in 0..<10_000 {
            advance(.milliseconds(1))
            checks.fire()
            serviceIsochronous()
            served.append(playedPackets)
        }
        #expect(served.last == served[100], "nothing moved once the event ring filled")
        let read = events()
        #expect(read.count < 32)
        #expect(!read.contains { $0.kind == .mfindexWrap })
        advance(.milliseconds(1))
        serviceIsochronous()
        let after = events()
        #expect(after.filter { Self.code($0) == 23 }.count == 1)
        #expect(isochronous.missed.withLock { $0 } > 0)
    }

    // MARK: - Transfers

    // SIA and Frame ID TDs move at their times, and a wake 5 ms late moves both without Missed Service.
    @Test func catchesUpAfterALateWake() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        let rung = microframe
        queueIsochronous(isochronousOutRing)
        queueIsochronous(isochronousOutRing, frame: Int(rung / 8) + 4)
        ring(slot: slot, Self.isochronousOutDCI)
        let first = try #require(serviceIsochronous())
        #expect(XHCIController.microframes(in: first - .seconds(100)) == (rung + 16 + 7) / 8 * 8)
        advance(first - clock.now.withLock { $0 } + .milliseconds(5))
        serviceIsochronous()
        #expect(playedPackets == 2)
        let reported = events()
        #expect(reported.prefix(2).map(Self.code) == [1, 1])
        #expect(!reported.contains { Self.code($0) == 23 })
    }

    // The Frame ID's window is the doorbell's: a TD rung IST and 10 microframes ahead keeps its frame however late the
    // scheduler runs.
    @Test func judgesTheWindowWhenTheTDIsRung() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        let frame = Int((microframe + 16 + 10 + 7) / 8)
        queueIsochronous(isochronousOutRing, frame: frame)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(3))
        serviceIsochronous()
        #expect(events().isEmpty)
        advance(.milliseconds(1))
        serviceIsochronous()
        #expect(events().first.map(Self.code) == 1)
    }

    @Test func reportsAnEmptyRingOnce() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(2))
        serviceIsochronous()
        #expect(events().map(Self.code) == [1])
        advance(.milliseconds(1))
        serviceIsochronous()
        let underrun = try #require(nextEvent())
        #expect(Self.code(underrun) == 14 && underrun.parameter == 0)
        advance(.milliseconds(5))
        #expect(serviceIsochronous() == nil)
        #expect(events().isEmpty)
    }

    // 98 bytes of the microphone, then 94 of 98 with ISP, and the 4-byte feedback each millisecond.
    @Test func movesIsochronousINData() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81, 0x82])
        queueIsochronous(isochronousInRing, length: 98)
        queueIsochronous(isochronousInRing, length: 98, isp: true, buffer: Self.packets + 0x100)
        queueIsochronous(feedbackRing, length: 4, buffer: Self.packets + 0x200)
        queueIsochronous(feedbackRing, length: 4, buffer: Self.packets + 0x204)
        ring(slot: slot, Self.isochronousInDCI)
        ring(slot: slot, Self.feedbackDCI)
        advance(.milliseconds(2))
        serviceIsochronous()
        isochronous.recorded.withLock { $0 = Data(repeating: 0x33, count: 94) }
        advance(.milliseconds(1))
        serviceIsochronous()
        let reported = events()
        let microphone = reported.filter { $0.control >> 16 & 0x1F == Self.isochronousInDCI }
        #expect(microphone.map(Self.code) == [1, 13])
        #expect(microphone.last.map { $0.status & 0xFF_FFFF } == 4)
        #expect(memory.read(Self.packets, count: 98) == Data(repeating: 0x5A, count: 98))
        let feedback = reported.filter { $0.control >> 16 & 0x1F == Self.feedbackDCI }
        #expect(feedback.map(Self.code) == [1, 1])
        #expect(memory.read(Self.packets + 0x200, count: 4) == Data([0, 0, 0x30, 0]))
    }

    // What a device of the Mac's makes of each packet at its TD's time (ADR-0208): none in its ring is Missed Service,
    // a failed interval USB Transaction Error and a packet past the TD's room Isoch Buffer Overrun, and the endpoint
    // goes on after each.
    @Test func reportsWhatTheDeviceMadeOfEachPacket() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81, 0x82])
        isochronous.outcomes.withLock {
            $0 = [0x82: [.missed, .failed, .moved(Data(repeating: 0x11, count: 120))], 0x01: [.missed]]
        }
        for index in 0..<3 {
            queueIsochronous(isochronousInRing, length: 98, buffer: Self.packets + UInt64(index) * 0x100)
        }
        queueIsochronous(isochronousOutRing, buffer: Self.packets + 0x400)
        ring(slot: slot, Self.isochronousInDCI)
        ring(slot: slot, Self.isochronousOutDCI)
        for _ in 0..<5 {
            advance(.milliseconds(1))
            serviceIsochronous()
        }
        let reported = events()
        let microphone = reported.filter { $0.control >> 16 & 0x1F == Self.isochronousInDCI }
        #expect(microphone.prefix(3).map(Self.code) == [23, 4, 22])
        #expect(microphone.first?.parameter == isochronousInRing.base, "at the TD's last TRB")
        #expect(memory.read(Self.packets + 0x200, count: 98) == Data(repeating: 0x11, count: 98))
        let speaker = reported.filter { $0.control >> 16 & 0x1F == Self.isochronousOutDCI }
        #expect(speaker.first.map(Self.code) == 23)
        #expect(playedPackets == 0)
        #expect(endpointState(Self.isochronousInDCI) == 1, "Running")
        #expect(endpointState(Self.isochronousOutDCI) == 1, "Running")
    }

    // A device plugged in while the machine runs, as a device of the Mac's is, declares isochronous endpoints that
    // take TDs at their times (ADR-0208).
    @Test func movesAPluggedDevicesIsochronousTDs() throws {
        start()
        let plugged = Isochronous()
        #expect(try controller.plug(plugged, superSpeed: false) == 13)
        _ = events()
        let slot = try configureIsochronous(port: 13)
        plugged.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(3))
        serviceIsochronous()
        #expect(plugged.played.withLock { $0.count } == 1)
        #expect(playedPackets == 0, "the sound device on port 9 took none")
        #expect(events().first.map(Self.code) == 1)
    }

    // A stream's start names its first TD's TRBs and the flags that decide how a short IN packet is reported.
    @Test func namesAStreamsFirstTD() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81, 0x82])
        queueIsochronous(isochronousInRing, length: 98, isp: true)
        ring(slot: slot, Self.isochronousInDCI)
        let line = try #require(notices.lines.withLock { $0 }.first { $0.contains("starts a stream") })
        #expect(line.contains("endpoint 5 starts a stream with SIA"), "\(line)")
        #expect(line.hasSuffix("microframes ahead; its first TD: isoch 98 IOC ISP"), "\(line)")
    }

    // Stop Endpoint before a TD's time: Stopped - Length Invalid at the dequeue pointer, and the TD waits on the ring.
    @Test func stopsAnIsochronousEndpoint() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        let stopped = stopEndpoint(slot: slot, Self.isochronousOutDCI, suspend: false)
        #expect(stopped.map(Self.code) == [27, 1])
        #expect(stopped.first?.parameter == isochronousOutRing.base)
        advance(.milliseconds(5))
        #expect(serviceIsochronous() == nil)
        #expect(playedPackets == 0)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(5))
        serviceIsochronous()
        #expect(playedPackets == 1)
    }

    @Test func quiesceAndStopParkTheScheduler() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        advance(.milliseconds(5))
        controller.quiesce()
        #expect(serviceIsochronous() == nil)
        #expect(playedPackets == 0)
        controller.resume()
        serviceIsochronous()
        #expect(playedPackets == 1)
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        controller.stop()
        advance(.milliseconds(5))
        #expect(serviceIsochronous() == nil)
        #expect(playedPackets == 1)
    }

    // With the scheduler's thread: a TD that waited while events backed up moves once the driver reads them, without
    // another doorbell.
    @Test(.timeLimit(.minutes(1))) func theThreadMovesATDOnceEventsAreRead() throws {
        let fixture = XHCITests(onItsOwnQueue: true, isochronousThread: true)
        defer { fixture.controller.stop() }
        fixture.start()
        let slot = try fixture.configureIsochronous()
        fixture.isochronous.declare([0x01, 0x81])
        for _ in 0..<15 {
            fixture.enqueue(fixture.commandRing, 0, control: 23 << 10)
        }
        fixture.set(0x2000, 0)
        // About 0.7 s ahead, so that it is still to come once the driver reads.
        fixture.queueIsochronous(fixture.isochronousOutRing, frame: Int(fixture.register(0x1000) >> 3) + 700)
        fixture.ring(slot: slot, Self.isochronousOutDCI)
        Thread.sleep(forTimeInterval: 0.2)
        #expect(fixture.playedPackets == 0)
        #expect(fixture.events().count == 15)
        #expect(fixture.eventually { fixture.playedPackets == 1 })
        #expect(fixture.isochronous.missed.withLock { $0 } == 0)
    }

    // A saved controller goes on with the judged TDs at their targets, and the port's slot.
    @Test func savesIsochronousEndpoints() throws {
        start()
        let slot = try configureIsochronous()
        isochronous.declare([0x01, 0x81])
        queueIsochronous(isochronousOutRing)
        queueIsochronous(isochronousOutRing)
        ring(slot: slot, Self.isochronousOutDCI)
        let target = try #require(serviceIsochronous())
        controller.quiesce()
        let saved = try controller.capture()
        guard case .xhci(let state) = saved else { throw XHCITestFailure.notAController }
        #expect(state.owners[8] == Int(slot))
        let endpoint = state.slots.first?.endpoints.first { $0.number == Int(Self.isochronousOutDCI) }
        #expect(endpoint?.isochronous?.judged.count == 2)
        let restored = XHCIController(
            memory: memory,
            devices: [input.keyboard, input.tablet, loopback, nil, nil, nil, nil, nil, isochronous, input.mouse],
            interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { [clock] in clock.now.withLock { $0 } },
            after: { _, _ in }, isochronousThread: false)
        try restored.restore(saved)
        restored.resume()
        #expect(restored.serviceIsochronous() == target)
        advance(target - clock.now.withLock { $0 } + .milliseconds(1))
        _ = restored.serviceIsochronous()
        #expect(playedPackets == 2)
    }
}

enum XHCITestFailure: Error {
    case notAController
}
