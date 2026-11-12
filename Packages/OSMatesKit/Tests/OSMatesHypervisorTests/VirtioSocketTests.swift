import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// The virtio socket device as Linux's vmw_vsock_virtio_transport drives it, with the guest's side played by the test
// (VIRTIO 1.3, 5.10, ADR-0187).
@Suite(.timeLimit(.minutes(1))) final class VirtioSocketTests {
    let driver = VirtioDriver()
    let device: VirtioSocket
    static let features = VirtioPCIFunction.version1 | VirtioSocket.streamFeature
    static let agentPort: UInt32 = 1023
    static let room = 4096 + VsockHeader.size

    init() {
        let sender = driver.interruptSender
        device = VirtioSocket(memory: driver.memory, interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(device)
    }

    deinit {
        device.stop()
    }

    // The driver's start: receive buffers of 4 KiB and a header, as Linux posts, and event buffers.
    func start(receiveBuffers: Int = 8, eventBuffers: Int = 4) {
        driver.start(features: Self.features, queueSizes: [16, 16, 8])
        give(receiveBuffers: receiveBuffers)
        for _ in 0..<eventBuffers {
            driver.post(on: VirtioSocket.Queue.event, writable: [driver.room(4)])
        }
        driver.notify(VirtioSocket.Queue.event)
        device.drain()
    }

    func give(receiveBuffers count: Int) {
        for _ in 0..<count {
            driver.post(on: VirtioSocket.Queue.receive, writable: [driver.room(Self.room)])
        }
        driver.notify(VirtioSocket.Queue.receive)
    }

    // What the device delivered since the last call, as the driver reads it.
    func received() -> [(header: VsockHeader, payload: [UInt8])] {
        device.drain()
        return driver.used(on: VirtioSocket.Queue.receive).compactMap { head, written in
            let buffer = driver.buffers(ofChain: head, on: VirtioSocket.Queue.receive)[0]
            let bytes = driver.read(buffer, count: written)
            return VsockHeader(bytes).map { ($0, Array(bytes.dropFirst(VsockHeader.size))) }
        }
    }

    // Waits for the device to deliver at least one packet.
    func awaitReceived() async throws -> [(header: VsockHeader, payload: [UInt8])] {
        let clock = ContinuousClock()
        let end = clock.now + .seconds(10)
        while clock.now < end {
            let packets = received()
            if !packets.isEmpty { return packets }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the device delivered nothing")
        return []
    }

    func send(_ header: VsockHeader, _ payload: [UInt8] = []) {
        var header = header
        header.length = UInt32(payload.count)
        driver.post(on: VirtioSocket.Queue.transmit, readable: [driver.buffer(header.bytes + payload)])
        driver.notify(VirtioSocket.Queue.transmit)
        device.drain()
    }

    func guestHeader(
        _ operation: VsockHeader.Operation, from guestPort: UInt32 = agentPort, to hostPort: UInt32,
        allocation: UInt32 = 256 << 10, forwarded: UInt32 = 0, flags: UInt32 = 0
    ) -> VsockHeader {
        VsockHeader(
            sourceCID: VirtioSocket.guestCID, destinationCID: VirtioSocket.hostCID, sourcePort: guestPort,
            destinationPort: hostPort, operation: operation, flags: flags, bufferAllocation: allocation,
            forwardCount: forwarded)
    }

    // The host's request, answered by the guest's listener.
    func connect(allocation: UInt32 = 256 << 10) async throws -> SocketConnections.Key {
        let opening = Task { [device] in try await device.open(toPort: Self.agentPort, within: .seconds(10)) }
        let request = try #require(try await awaitReceived().first)
        #expect(request.header.kind == .request)
        send(guestHeader(.response, to: request.header.sourcePort, allocation: allocation))
        return try await opening.value
    }

    // MARK: - The device

    @Test func describesItself() {
        #expect(device.readConfiguration(at: 0, width: 4) == 0x1053_1AF4, "virtio-vsock, non-transitional")
        #expect(device.readConfiguration(at: 0x08, width: 4) >> 8 == 0x07_8000, "other communications device")
        #expect(driver.configuration(0, width: 8) == 3, "the guest's context")
        #expect(driver.offeredFeatures & VirtioSocket.streamFeature != 0)
    }

    @Test func theHostConnectsToTheGuestsListener() async throws {
        start()
        let opening = Task { [device] in try await device.open(toPort: Self.agentPort, within: .seconds(10)) }
        let request = try #require(try await awaitReceived().first)
        #expect(request.header.kind == .request)
        #expect(request.header.sourceCID == 2 && request.header.destinationCID == 3)
        #expect(request.header.sourcePort == VirtioSocket.firstHostPort)
        #expect(request.header.destinationPort == Self.agentPort)
        #expect(request.header.type == VsockHeader.stream)
        #expect(request.header.bufferAllocation == SocketConnections.allocation)
        send(guestHeader(.response, to: request.header.sourcePort))
        let key = try await opening.value
        #expect(key == SocketConnections.Key(host: VirtioSocket.firstHostPort, guest: Self.agentPort))
    }

    @Test func aResetFromTheGuestRefusesTheConnection() async throws {
        start()
        let opening = Task { [device] in try await device.open(toPort: 22, within: .seconds(10)) }
        let request = try #require(try await awaitReceived().first)
        send(guestHeader(.reset, from: 22, to: request.header.sourcePort))
        await #expect(throws: HypervisorError.self) { try await opening.value }
    }

    @Test func aDriverThatHasNotStartedRefusesAtOnce() async {
        await #expect(throws: HypervisorError.self) {
            try await self.device.open(toPort: Self.agentPort, within: .seconds(10))
        }
    }

    @Test func aGuestThatDoesNotAnswerIsGivenUpAndReset() async throws {
        start()
        await #expect(throws: HypervisorError.self) {
            try await self.device.open(toPort: Self.agentPort, within: .milliseconds(100))
        }
        let packets = received()
        #expect(packets.map(\.header.kind) == [.request, .reset])
    }

    @Test func bytesGoBothWaysWithinCredit() async throws {
        start()
        let key = try await connect()
        #expect(device.give(Data("hello".utf8), to: key) == .taken)
        let sent = try #require(try await awaitReceived().first)
        #expect(sent.header.kind == .readWrite && sent.header.length == 5 && sent.payload == Array("hello".utf8))
        give(receiveBuffers: 1)

        send(guestHeader(.readWrite, to: key.host), Array("world".utf8))
        #expect(device.take(from: key, upTo: 64) == .bytes(Data("world".utf8)))
        #expect(device.take(from: key, upTo: 64) == .empty)
    }

    // The guest's buffer holds 8 bytes: the device sends that much, asks for credit once, and goes on as the guest
    // says it took them.
    @Test func waitsForTheGuestsCredit() async throws {
        start()
        let key = try await connect(allocation: 8)
        #expect(device.give(Data(repeating: 7, count: 20), to: key) == .taken)
        let first = try await awaitReceived()
        #expect(first.map(\.header.kind) == [.readWrite, .creditRequest])
        #expect(first.first?.payload.count == 8)
        give(receiveBuffers: 2)
        send(guestHeader(.creditUpdate, to: key.host, allocation: 8, forwarded: 8))
        let second = try await awaitReceived()
        #expect(second.first?.header.kind == .readWrite && second.first?.payload.count == 8)
    }

    // Nothing listens on the host: a guest's request, and a packet of no connection, are reset.
    @Test func resetsWhatTheGuestStartsItself() async throws {
        start()
        send(guestHeader(.request, from: 5000, to: 80))
        let packets = try await awaitReceived()
        #expect(packets.map(\.header.kind) == [.reset])
        #expect(packets.first?.header.destinationPort == 5000 && packets.first?.header.sourcePort == 80)
        send(guestHeader(.reset, from: 5000, to: 81))
        #expect(received().isEmpty, "a reset is never answered")
    }

    // A packet that claims another context is no packet of the guest's.
    @Test func dropsAPacketFromAnotherContext() async throws {
        start()
        let key = try await connect()
        var spoofed = guestHeader(.readWrite, to: key.host)
        spoofed.sourceCID = 2
        send(spoofed, [1, 2, 3])
        #expect(device.take(from: key, upTo: 64) == .empty)
        #expect(received().isEmpty)
    }

    // Bytes past the credit the device gave break the protocol, and the connection.
    @Test func resetsAGuestThatSendsPastItsCredit() async throws {
        start()
        let key = try await connect()
        for _ in 0..<5 {
            send(guestHeader(.readWrite, to: key.host), [UInt8](repeating: 1, count: 60_000))
        }
        let packets = try await awaitReceived()
        #expect(packets.last?.header.kind == .reset)
        #expect(device.take(from: key, upTo: 64) == .gone)
    }

    // The guest closes: the host takes what it had sent, then the connection ends with the device's reset.
    @Test func aGuestsCloseEndsTheConnectionOnceTheHostHasItAll() async throws {
        start()
        let key = try await connect()
        send(guestHeader(.readWrite, to: key.host), [9, 9])
        send(
            guestHeader(
                .shutdown, to: key.host, flags: VsockHeader.shutdownSend | VsockHeader.shutdownReceive))
        #expect(received().isEmpty, "the host has yet to take the bytes")
        #expect(device.take(from: key, upTo: 64) == .bytes(Data([9, 9])))
        let packets = try await awaitReceived()
        #expect(packets.map(\.header.kind) == [.reset])
        #expect(device.take(from: key, upTo: 64) == .gone)
    }

    // The host's end: bytes written to it reach the guest, the guest's reach it, and its close reaches the guest as a
    // shutdown.
    @Test func carriesASocketsBytes() async throws {
        start()
        let opening = Task { [device] in try await device.connect(toPort: Self.agentPort, within: .seconds(10)) }
        let request = try #require(try await awaitReceived().first)
        send(guestHeader(.response, to: request.header.sourcePort))
        let handle = try await opening.value
        give(receiveBuffers: 1)
        try handle.write(contentsOf: Data("ping".utf8))
        let ping = try #require(try await awaitReceived().first)
        #expect(ping.header.kind == .readWrite && ping.payload == Array("ping".utf8))
        give(receiveBuffers: 1)

        send(guestHeader(.readWrite, to: request.header.sourcePort), Array("pong".utf8))
        #expect(try handle.read(upToCount: 4) == Data("pong".utf8))
        shutdown(handle.fileDescriptor, SHUT_WR)
        let shutdown = try #require(try await awaitReceived().first)
        #expect(shutdown.header.kind == .shutdown && shutdown.header.flags == VsockHeader.shutdownSend)
        give(receiveBuffers: 1)
        send(guestHeader(.shutdown, to: request.header.sourcePort, flags: VsockHeader.shutdownSend))
        #expect(try await awaitReceived().map(\.header.kind) == [.reset])
        #expect((try handle.readToEnd() ?? Data()).isEmpty, "the host reads the end")
    }

    // A driver's reset ends every connection, and the host's ends hear it.
    @Test func aDriverResetEndsTheConnections() async throws {
        start()
        let key = try await connect()
        driver.setCommon(0x14, 0, width: 1)
        #expect(device.take(from: key, upTo: 64) == .gone)
        #expect(device.give(Data([1]), to: key) == .gone)
    }

    // MARK: - Saved state (ADR-0064)

    // A restored device holds the buffers it held, tells the guest its connections are gone, and takes no host
    // connection before the guest has heard it.
    @Test func aRestoreResetsTheGuestsConnections() async throws {
        start(eventBuffers: 2)
        _ = try await connect()
        device.quiesce()
        let saved = device.capture()
        let sender = driver.interruptSender
        let restored = VirtioSocket(memory: driver.memory, interruptLine: sender.line, sendMessage: sender.message)
        defer { restored.stop() }
        try restored.restore(saved)
        #expect(restored.capture() == saved)
        driver.takeUp(restored)
        await #expect(throws: HypervisorError.self) {
            try await restored.open(toPort: Self.agentPort, within: .seconds(1))
        }
        restored.resume()
        restored.drain()
        let events = driver.used(on: VirtioSocket.Queue.event)
        #expect(events.count == 1 && events.first?.written == 4)
        let head = try #require(events.first?.head)
        let buffer = driver.buffers(ofChain: head, on: VirtioSocket.Queue.event)[0]
        #expect(driver.read(buffer, count: 4) == [0, 0, 0, 0], "VIRTIO_VSOCK_EVENT_TRANSPORT_RESET")
    }

    @Test func refusesAStateOfAnotherContext() throws {
        start()
        device.quiesce()
        guard case .socket(var saved) = device.capture() else {
            Issue.record("another device's state")
            return
        }
        saved.guestCID = 4
        let other = VirtioSocket(memory: driver.memory, interruptLine: { _ in }, sendMessage: { _, _ in })
        defer { other.stop() }
        #expect(throws: HypervisorError.self) { try other.restore(.socket(saved)) }
    }

    // MARK: - Which transport

    // Windows keeps the serial port of ADR-0028; Linux, and a spec file's guest without a system, take the socket
    // device, and the bus gives it a slot after the file system.
    @Test func theGuestsSystemPicksTheTransport() throws {
        #expect(GuestAgentTransport(guestSystem: .windows) == .serialPort)
        #expect(GuestAgentTransport(guestSystem: .linux) == .socket)
        #expect(GuestAgentTransport(guestSystem: nil) == .socket)
        let slots = try #require(PCISlots(diskCount: 2, socket: true))
        #expect(slots.socket == 7 && slots.fileSystem == 6)
        #expect(PCISlots(diskCount: 2)?.socket == nil)
        #expect(PCISlots(diskCount: 26, socket: true)?.socket == 31)
        #expect(PCISlots(diskCount: 27, socket: true) == nil)
    }
}

// The connections' protocol alone (5.10.6).
@Suite struct SocketConnectionsTests {
    let key = SocketConnections.Key(host: 49152, guest: 1023)

    func header(
        _ operation: VsockHeader.Operation, allocation: UInt32 = 1 << 16, forwarded: UInt32 = 0, flags: UInt32 = 0,
        length: Int = 0
    ) -> VsockHeader {
        VsockHeader(
            sourceCID: 3, destinationCID: 2, sourcePort: key.guest, destinationPort: key.host,
            length: UInt32(length), operation: operation, flags: flags, bufferAllocation: allocation,
            forwardCount: forwarded)
    }

    func connected(allocation: UInt32 = 1 << 16) -> SocketConnections {
        var connections = SocketConnections(guestCID: 3)
        let opened = connections.open(key)
        let request = connections.next(room: 4096)
        let changes = connections.receive(header(.response, allocation: allocation), payload: Data())
        #expect(opened && request?.packet.header.kind == .request && changes == [.accepted(key)])
        return connections
    }

    @Test func theHeaderRoundTrips() {
        let header = header(.readWrite, allocation: 7, forwarded: 9, flags: 3, length: 11)
        #expect(header.bytes.count == VsockHeader.size)
        #expect(VsockHeader(header.bytes) == header)
        #expect(VsockHeader(Array(header.bytes.prefix(43))) == nil)
    }

    @Test func tellsTheGuestTheHostsCreditOnceAQuarterCameFree() {
        var connections = connected()
        let quarter = Int(SocketConnections.allocation / 4)
        for _ in 0..<(quarter / 4096) {
            _ = connections.receive(header(.readWrite, length: 4096), payload: Data(count: 4096))
        }
        let none = connections.next(room: 4096)
        #expect(none == nil)
        _ = connections.take(from: key, upTo: quarter - 1)
        let early = connections.next(room: 4096)
        #expect(early == nil, "less than a quarter")
        _ = connections.take(from: key, upTo: 1)
        let update = connections.next(room: 4096)?.packet.header
        #expect(update?.kind == .creditUpdate && update?.forwardCount == UInt32(quarter))
    }

    @Test func answersACreditRequest() {
        var connections = connected()
        _ = connections.receive(header(.creditRequest), payload: Data())
        let update = connections.next(room: 4096)
        #expect(update?.packet.header.kind == .creditUpdate)
    }

    // The host's last bytes go before its shutdown.
    @Test func shutsDownAfterTheHostsLastBytes() {
        var connections = connected()
        let given = connections.give(Data([1, 2]), to: key)
        connections.hostEnded(key)
        let late = connections.give(Data([3]), to: key)
        #expect(given == .taken && late == .gone)
        let bytes = connections.next(room: 4096)
        #expect(bytes?.packet.payload == Data([1, 2]))
        let shutdown = connections.next(room: 4096)?.packet.header
        #expect(shutdown?.kind == .shutdown && shutdown?.flags == VsockHeader.shutdownSend)
        let none = connections.next(room: 4096)
        #expect(none == nil)
        _ = connections.receive(header(.shutdown, flags: VsockHeader.shutdownSend), payload: Data())
        let finished = connections.take(from: key, upTo: 8)
        #expect(finished == .finished)
        let reset = connections.next(room: 4096)
        #expect(reset?.packet.header.kind == .reset && reset?.ended == key)
        #expect(connections.isEmpty)
    }

    // A packet fits its buffer: the payload takes the room after the header.
    @Test func fillsABufferAsFarAsItHolds() {
        var connections = connected()
        _ = connections.give(Data(count: 10_000), to: key)
        let packet = connections.next(room: VsockHeader.size + 100)
        let none = connections.next(room: VsockHeader.size - 1)
        #expect(packet?.packet.payload.count == 100 && none == nil)
    }

    @Test func holdsAtMostItsLimitOfTheHostsBytes() {
        var connections = connected(allocation: 0)
        let first = connections.give(Data(count: SocketConnections.hostLimit), to: key)
        let second = connections.give(Data([1]), to: key)
        #expect(first == .taken && second == .full)
    }

    // Connections take turns, so a busy one leaves the others their buffers.
    @Test func connectionsTakeTurns() {
        var connections = SocketConnections(guestCID: 3)
        let other = SocketConnections.Key(host: 49153, guest: 1023)
        _ = connections.open(key)
        _ = connections.open(other)
        for _ in 0..<2 { _ = connections.next(room: 4096) }
        for accepted in [key, other] {
            _ = connections.receive(
                VsockHeader(
                    sourceCID: 3, destinationCID: 2, sourcePort: accepted.guest, destinationPort: accepted.host,
                    operation: .response, bufferAllocation: 1 << 20),
                payload: Data())
            _ = connections.give(Data(count: 20_000), to: accepted)
        }
        let ports = (0..<4).compactMap { _ in connections.next(room: 4096)?.packet.header.sourcePort }
        #expect(ports == [49152, 49153, 49152, 49153])
    }

    @Test func refusesMoreThanItsConnections() {
        var connections = SocketConnections(guestCID: 3)
        let opened = (0..<UInt32(SocketConnections.mostConnections)).map { port in
            connections.open(SocketConnections.Key(host: 50000 + port, guest: 1023))
        }
        let beyond = connections.open(SocketConnections.Key(host: 60000, guest: 1023))
        let reused = connections.open(SocketConnections.Key(host: 50000, guest: 1023))
        #expect(opened.allSatisfy { $0 } && !beyond && !reused)
    }
}
