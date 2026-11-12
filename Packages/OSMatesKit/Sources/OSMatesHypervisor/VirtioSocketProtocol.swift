import Foundation

// VIRTIO 1.3, 5.10.6, whose section numbers these are; `SocketConnections` checks a driver's header, guest data.
struct VsockHeader: Equatable, Sendable {
    static let size = 44

    enum Operation: UInt16, Sendable {
        case request = 1
        case response = 2
        case reset = 3
        case shutdown = 4
        case readWrite = 5
        case creditUpdate = 6
        case creditRequest = 7
    }

    // VIRTIO_VSOCK_TYPE_STREAM; SEQPACKET is not offered.
    static let stream: UInt16 = 1
    // VIRTIO_VSOCK_SHUTDOWN_F_RECEIVE and _SEND (5.10.6.6).
    static let shutdownReceive: UInt32 = 1
    static let shutdownSend: UInt32 = 2

    var sourceCID: UInt64
    var destinationCID: UInt64
    var sourcePort: UInt32
    var destinationPort: UInt32
    var length: UInt32
    var type: UInt16
    var operation: UInt16
    var flags: UInt32
    var bufferAllocation: UInt32
    var forwardCount: UInt32

    init(
        sourceCID: UInt64, destinationCID: UInt64, sourcePort: UInt32, destinationPort: UInt32, length: UInt32 = 0,
        type: UInt16 = VsockHeader.stream, operation: Operation, flags: UInt32 = 0, bufferAllocation: UInt32 = 0,
        forwardCount: UInt32 = 0
    ) {
        self.sourceCID = sourceCID
        self.destinationCID = destinationCID
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.length = length
        self.type = type
        self.operation = operation.rawValue
        self.flags = flags
        self.bufferAllocation = bufferAllocation
        self.forwardCount = forwardCount
    }

    init?(_ bytes: [UInt8]) {
        guard bytes.count >= Self.size else { return nil }
        func field<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
            (0..<MemoryLayout<T>.size).reduce(T.zero) { value, index in
                value | T(bytes[offset + index]) << (8 * index)
            }
        }
        sourceCID = field(0, UInt64.self)
        destinationCID = field(8, UInt64.self)
        sourcePort = field(16, UInt32.self)
        destinationPort = field(20, UInt32.self)
        length = field(24, UInt32.self)
        type = field(28, UInt16.self)
        operation = field(30, UInt16.self)
        flags = field(32, UInt32.self)
        bufferAllocation = field(36, UInt32.self)
        forwardCount = field(40, UInt32.self)
    }

    var bytes: [UInt8] {
        AML.bytes(sourceCID) + AML.bytes(destinationCID) + AML.bytes(sourcePort) + AML.bytes(destinationPort)
            + AML.bytes(length) + AML.bytes(type) + AML.bytes(operation) + AML.bytes(flags)
            + AML.bytes(bufferAllocation) + AML.bytes(forwardCount)
    }

    var kind: Operation? { Operation(rawValue: operation) }
}

// The protocol of 5.10.6, free of I/O so that it is tested without a device.
struct SocketConnections {
    struct Key: Hashable, Comparable, Sendable, CustomStringConvertible {
        var host: UInt32
        var guest: UInt32

        static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.host, lhs.guest) < (rhs.host, rhs.guest)
        }

        var description: String { "host port \(host) to guest port \(guest)" }
    }

    enum Change: Equatable, Sendable {
        // The guest answered the host's request, or reset it.
        case accepted(Key)
        case refused(Key)
        // The connection is gone; its host end hangs up.
        case ended(Key)
    }

    struct Packet: Equatable, Sendable {
        var header: VsockHeader
        var payload: Data
    }

    struct Delivery: Equatable, Sendable {
        var packet: Packet
        var ended: Key?
    }

    // Linux's default receive buffer (5.10.6.3).
    static let allocation: UInt32 = 256 << 10
    // What a host end gives before it waits for the guest's credit.
    static let hostLimit = Int(allocation)
    // VIRTIO_VSOCK_MAX_PKT_BUF_SIZE.
    static let largestPayload = 64 << 10
    static let mostConnections = 32

    private struct Connection {
        var accepted = false
        var requested = false
        // buf_alloc and fwd_cnt from the guest's latest packet.
        var peerAllocation: UInt32 = 0
        var peerForwarded: UInt32 = 0
        // Both wrap, as 5.10.6.3 counts them.
        var sent: UInt32 = 0
        var forwarded: UInt32 = 0
        var told: UInt32 = 0
        var toGuest = ByteQueue()
        var fromGuest = ByteQueue()
        // The host sends no more, and the guest was told so.
        var hostDone = false
        var shutdownSent = false
        var guestDone = false
        var guestReadsNoMore = false
        var owesCredit = false
        var askedCredit = false
        // A reset goes to the guest, after which the connection is gone.
        var resets = false

        var credit: Int {
            let inFlight = sent &- peerForwarded
            return inFlight < peerAllocation ? Int(peerAllocation - inFlight) : 0
        }
    }

    let guestCID: UInt64
    private var connections: [Key: Connection] = [:]
    // Resets for packets of no connection, as 5.10.6.4 has them answered.
    private var unknownResets: [VsockHeader] = []
    // The connections take turns, from the one after the last served.
    private var lastServed: Key?

    init(guestCID: UInt64) {
        self.guestCID = guestCID
    }

    var keys: [Key] { connections.keys.sorted() }
    var isEmpty: Bool { connections.isEmpty && unknownResets.isEmpty }

    func isAccepted(_ key: Key) -> Bool {
        connections[key]?.accepted == true
    }

    // A request to the guest's port from a host port no connection holds; false when the table is full.
    mutating func open(_ key: Key) -> Bool {
        guard connections[key] == nil, connections.count < Self.mostConnections else { return false }
        connections[key] = Connection()
        return true
    }

    // MARK: - From the guest

    // A packet that is not the guest's to the host is dropped.
    mutating func receive(_ header: VsockHeader, payload: Data) -> [Change] {
        guard header.sourceCID == guestCID, header.destinationCID == VirtioSocket.hostCID else { return [] }
        let key = Key(host: header.destinationPort, guest: header.sourcePort)
        guard var connection = connections[key], !connection.resets else {
            // Nothing listens on the host, and a reset is never answered (5.10.6.4).
            if header.kind != .reset { answerUnknown(header) }
            return []
        }
        guard header.type == VsockHeader.stream, let operation = header.kind else {
            return reset(key, &connection)
        }
        connection.peerAllocation = header.bufferAllocation
        connection.peerForwarded = header.forwardCount
        connection.askedCredit = false
        var changes: [Change] = []
        switch operation {
        case .request:
            return reset(key, &connection)
        case .response:
            guard connection.requested, !connection.accepted else { return reset(key, &connection) }
            connection.accepted = true
            changes.append(.accepted(key))
        case .reset:
            connections[key] = nil
            return [connection.accepted ? .ended(key) : .refused(key)]
        case .shutdown:
            guard connection.accepted else { return reset(key, &connection) }
            connection.guestDone = connection.guestDone || header.flags & VsockHeader.shutdownSend != 0
            if header.flags & VsockHeader.shutdownReceive != 0 {
                connection.guestReadsNoMore = true
                connection.toGuest = ByteQueue()
            }
        case .readWrite:
            // Bytes past the credit the device gave, or after the guest's own shutdown, break the protocol.
            guard connection.accepted, !connection.guestDone,
                connection.fromGuest.count + payload.count <= Int(Self.allocation)
            else { return reset(key, &connection) }
            connection.fromGuest.append(payload)
        case .creditUpdate:
            break
        case .creditRequest:
            connection.owesCredit = true
        }
        connections[key] = connection
        return changes
    }

    private mutating func answerUnknown(_ header: VsockHeader) {
        unknownResets.append(
            VsockHeader(
                sourceCID: VirtioSocket.hostCID, destinationCID: guestCID, sourcePort: header.destinationPort,
                destinationPort: header.sourcePort, operation: .reset))
        // A guest that keeps sending to nobody gets the newest answers.
        unknownResets.removeFirst(max(0, unknownResets.count - Self.mostConnections))
    }

    private mutating func reset(_ key: Key, _ connection: inout Connection) -> [Change] {
        let accepted = connection.accepted
        connection.resets = true
        connection.toGuest = ByteQueue()
        connection.fromGuest = ByteQueue()
        connections[key] = connection
        return [accepted ? .ended(key) : .refused(key)]
    }

    // MARK: - To the guest

    // A reset that was sent ends its connection, which `ended` then names.
    mutating func next(room: Int) -> Delivery? {
        guard room >= VsockHeader.size else { return nil }
        if !unknownResets.isEmpty {
            return Delivery(packet: Packet(header: unknownResets.removeFirst(), payload: Data()))
        }
        let sorted = keys
        let start = lastServed.flatMap { last in sorted.firstIndex { $0 > last } } ?? 0
        for key in sorted[start...] + sorted[..<start] {
            guard var connection = connections[key] else { continue }
            lastServed = key
            if connection.resets {
                connections[key] = nil
                return Delivery(packet: Packet(header: header(.reset, key, &connection), payload: Data()), ended: key)
            }
            if !connection.requested {
                connection.requested = true
                let request = header(.request, key, &connection)
                connections[key] = connection
                return Delivery(packet: Packet(header: request, payload: Data()))
            }
            guard connection.accepted else { continue }
            if let packet = nextData(key, &connection, room: room) {
                connections[key] = connection
                return Delivery(packet: packet)
            }
            // The guest closed, or both ends are done, once the host took the guest's last bytes (5.10.6.6).
            if connection.guestDone, connection.shutdownSent || connection.guestReadsNoMore,
                connection.fromGuest.isEmpty
            {
                connections[key] = nil
                return Delivery(packet: Packet(header: header(.reset, key, &connection), payload: Data()), ended: key)
            }
        }
        return nil
    }

    private mutating func nextData(_ key: Key, _ connection: inout Connection, room: Int) -> Packet? {
        let credit = connection.credit
        if !connection.toGuest.isEmpty, !connection.guestReadsNoMore {
            if credit > 0 {
                let count = min(credit, room - VsockHeader.size, Self.largestPayload, connection.toGuest.count)
                let payload = connection.toGuest.take(upTo: count)
                var data = header(.readWrite, key, &connection)
                data.length = UInt32(payload.count)
                connection.sent &+= UInt32(payload.count)
                return Packet(header: data, payload: payload)
            }
            if !connection.askedCredit {
                connection.askedCredit = true
                return Packet(header: header(.creditRequest, key, &connection), payload: Data())
            }
        }
        if connection.owesCredit {
            return Packet(header: header(.creditUpdate, key, &connection), payload: Data())
        }
        if connection.hostDone, connection.toGuest.isEmpty || connection.guestReadsNoMore, !connection.shutdownSent {
            connection.shutdownSent = true
            var shutdown = header(.shutdown, key, &connection)
            shutdown.flags = VsockHeader.shutdownSend
            return Packet(header: shutdown, payload: Data())
        }
        return nil
    }

    // Every packet tells the guest the host's credit (5.10.6.3).
    private func header(_ operation: VsockHeader.Operation, _ key: Key, _ connection: inout Connection) -> VsockHeader {
        connection.told = connection.forwarded
        connection.owesCredit = false
        return VsockHeader(
            sourceCID: VirtioSocket.hostCID, destinationCID: guestCID, sourcePort: key.host,
            destinationPort: key.guest, operation: operation, bufferAllocation: Self.allocation,
            forwardCount: connection.forwarded)
    }

    // MARK: - The host's ends

    enum Given: Equatable, Sendable {
        case taken
        // The connection holds `hostLimit` of the host's bytes the guest has yet to take credit for.
        case full
        case gone
    }

    mutating func give(_ data: Data, to key: Key) -> Given {
        guard var connection = connections[key], connection.accepted, !connection.resets, !connection.hostDone else {
            return .gone
        }
        if connection.guestReadsNoMore { return .taken }
        guard connection.toGuest.count < Self.hostLimit else { return .full }
        connection.toGuest.append(data)
        connections[key] = connection
        return .taken
    }

    enum Taken: Equatable, Sendable {
        case bytes(Data)
        case empty
        // The guest sends no more and the host has it all.
        case finished
        case gone
    }

    // The guest hears of new credit once a quarter of its buffer came free, not after every read.
    mutating func take(from key: Key, upTo limit: Int) -> Taken {
        guard var connection = connections[key], connection.accepted, !connection.resets else { return .gone }
        guard !connection.fromGuest.isEmpty else { return connection.guestDone ? .finished : .empty }
        let bytes = connection.fromGuest.take(upTo: limit)
        connection.forwarded &+= UInt32(bytes.count)
        if connection.forwarded &- connection.told >= Self.allocation / 4 {
            connection.owesCredit = true
        }
        connections[key] = connection
        return .bytes(bytes)
    }

    // The host's program sends no more: the guest hears it after what it had sent.
    mutating func hostEnded(_ key: Key) {
        guard var connection = connections[key], !connection.resets else { return }
        connection.hostDone = true
        connections[key] = connection
    }

    // The host's program is gone, or gave up waiting for the guest to answer: the guest is reset.
    mutating func hostGone(_ key: Key) {
        guard var connection = connections[key], !connection.resets else { return }
        _ = reset(key, &connection)
    }

    // Every connection goes at once, without a packet, as for a driver's reset or the machine's end.
    mutating func removeAll() -> [Key] {
        defer {
            connections = [:]
            unknownResets = []
            lastServed = nil
        }
        return keys
    }
}
