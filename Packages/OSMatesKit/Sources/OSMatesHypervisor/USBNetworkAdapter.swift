import Foundation
import OSMatesDomain

// A USB 2.0 Ethernet adapter of the CDC Network Control Model (NCM 1.0 with its errata, whose section numbers these
// are, over CDC 1.2 and ECM 1.2), which Windows and Linux have drivers for. It speaks 16-bit transfer blocks only,
// and passes every frame its network link gives it once the host has selected the data interface.
final class USBNetworkAdapter: USBDevice, @unchecked Sendable {
    // `state` and `wake` are guarded by `lock`.
    static let product: UInt16 = 0x0004
    // The largest transfer block either way: what 16-bit blocks can describe, in whole 512-byte packets.
    static let blockSize = 0x8000
    // An Ethernet frame without its checksum (3.6).
    static let frameSize = 1514
    // Frames the host has not read yet; a network sends on regardless, and an adapter nobody reads drops them.
    static let queueLimit = 1024
    // What a USB 2.0 high-speed link carries at most, in bits a second.
    static let bitRate: UInt32 = 480_000_000
    private static let bulkIn: UInt8 = 0x81
    private static let bulkOut: UInt8 = 0x02
    private static let notification: UInt8 = 0x83
    private static let communicationsInterface: UInt16 = 0
    private static let dataInterface: UInt16 = 1
    // Directed, broadcast and multicast frames, which is all there is to pass (ECM 6.2.4).
    private static let defaultFilter: UInt16 = 0b1_1100

    let speed = USBSpeed.high
    private let macAddress: MACAddress
    private var transmit: @Sendable ([Data]) -> Void
    private let lock = NSLock()
    private var state = State()
    private var wake: (@Sendable () -> Void)?

    private struct State {
        var standard = USBStandardRequests()
        // The data interface's alternate setting: 0 has no endpoints, 1 the bulk pair (5.3).
        var dataSetting: UInt8 = 0
        var inputSize = USBNetworkAdapter.blockSize
        var packetFilter = USBNetworkAdapter.defaultFilter
        var received: [Data] = []
        var notifications: [Data] = []
        var sequence: UInt16 = 0
    }

    // `transmit` takes the frames the guest sends.
    init(macAddress: MACAddress, transmit: @escaping @Sendable ([Data]) -> Void) {
        self.macAddress = macAddress
        self.transmit = transmit
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    func reset() {
        lock.withLock { state = State() }
    }

    // Moves the adapter to another link to its network.
    func attach(transmit: @escaping @Sendable ([Data]) -> Void) {
        lock.withLock { self.transmit = transmit }
    }

    // Frames from the network, for the guest.
    func receive(_ frames: [Data]) {
        let wake: (@Sendable () -> Void)? = lock.withLock {
            guard state.dataSetting == 1, state.packetFilter != 0 else { return nil }
            let room = Self.queueLimit - state.received.count
            state.received.append(contentsOf: frames.filter { (14...Self.frameSize).contains($0.count) }.prefix(room))
            return self.wake
        }
        wake?()
    }

    // MARK: - Endpoints

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard state.standard.configuration != 0 else { return .pending }
            switch UInt8(endpoint) | 0x80 {
            case Self.notification:
                guard !state.standard.halted.contains(Self.notification) else { return .stalled }
                return state.notifications.isEmpty ? .pending : .completed(state.notifications.removeFirst())
            case Self.bulkIn where state.dataSetting == 1:
                guard !state.standard.halted.contains(Self.bulkIn) else { return .stalled }
                guard !state.received.isEmpty else { return .pending }
                // The host reads with room for the size it selected (3.2.1).
                let block = Self.block(
                    taking: &state.received, limit: min(length, state.inputSize), sequence: state.sequence)
                state.sequence &+= 1
                return .completed(block)
            default:
                return .pending
            }
        }
    }

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        let (refusal, transmit): (USBTransfer?, (@Sendable ([Data]) -> Void)?) = lock.withLock {
            guard endpoint == Int(Self.bulkOut), state.standard.configuration != 0, state.dataSetting == 1 else {
                return (.pending, nil)
            }
            return state.standard.halted.contains(Self.bulkOut) ? (.stalled, nil) : (nil, self.transmit)
        }
        if let refusal { return refusal }
        // A transfer is one block (3.1). What a block describes wrongly is not sent, and nothing more comes of it.
        let frames = Self.datagrams(in: data)
        if !frames.isEmpty {
            transmit?(frames)
        }
        return .completed(Data())
    }

    // MARK: - Transfer blocks

    // An NTB16 with as many of the first `frames` as fit `limit` bytes, which it removes: the header, one NDP16 right
    // after it, and the datagrams on 4-byte boundaries (3.2, 3.3). A frame that cannot fit at all is dropped.
    static func block(taking frames: inout [Data], limit: Int, sequence: UInt16) -> Data {
        var count = 0
        var size = 12 + 8 + 4
        while count < frames.count {
            let next = size + 4 + (frames[count].count + 3) & ~3
            guard next <= limit, next <= 0xFFFF else { break }
            size = next
            count += 1
        }
        guard count > 0 else {
            frames.removeFirst()
            return Data()
        }
        let pointers = 8 + 4 * (count + 1)
        let word = { (value: Int) in USBDescriptor.le(UInt16(value)) }
        var block = Data(Array("NCMH".utf8) + word(12) + USBDescriptor.le(sequence) + word(size) + word(12))
        block.append(contentsOf: Array("NCM0".utf8) + word(pointers) + word(0))
        var offset = 12 + pointers
        for frame in frames.prefix(count) {
            block.append(contentsOf: word(offset) + word(frame.count))
            offset += (frame.count + 3) & ~3
        }
        block.append(contentsOf: word(0) + word(0))
        for frame in frames.prefix(count) {
            block.append(frame)
            block.append(Data(count: (4 - frame.count % 4) % 4))
        }
        frames.removeFirst(count)
        return block
    }

    // The Ethernet frames an NTB16 from the host describes, following its NDP16s from the header on. A datagram
    // with a checksum ("NCM1") loses it unchecked: the network link adds its own.
    static func datagrams(in block: Data) -> [Data] {
        let block = Data(block)
        func word(_ offset: Int) -> Int { Int(block[offset]) | Int(block[offset + 1]) << 8 }
        guard block.count >= 12, block.prefix(4) == Data("NCMH".utf8), word(4) == 12 else { return [] }
        // A block length of zero leaves the length to the transfer (3.2.1).
        let end = word(8) == 0 ? block.count : min(word(8), block.count)
        var frames: [Data] = []
        var pointers = word(10)
        // A chain of NDPs that comes back to one it has been at ends there.
        var followed: Set<Int> = []
        while pointers != 0, followed.insert(pointers).inserted {
            guard pointers >= 12, pointers % 4 == 0, pointers + 16 <= end else { break }
            let signature = block.subdata(in: pointers..<pointers + 4)
            let checksum = signature == Data("NCM1".utf8) ? 4 : 0
            let length = word(pointers + 4)
            guard checksum == 4 || signature == Data("NCM0".utf8), length >= 16, length % 4 == 0,
                pointers + length <= end
            else { break }
            for entry in stride(from: pointers + 8, to: pointers + length, by: 4) {
                let (index, size) = (word(entry), word(entry + 2))
                // The first entry with a zero ends the list (3.7).
                guard index != 0, size != 0 else { break }
                guard index >= 12, index + size <= end, (14...Self.frameSize).contains(size - checksum) else {
                    continue
                }
                frames.append(block.subdata(in: index..<index + size - checksum))
            }
            pointers = word(pointers + 6)
        }
        return frames
    }

    // MARK: - Control endpoint

    func control(_ setup: USBSetup, data: Data) -> Data? {
        lock.withLock {
            let reply = handle(setup, data: data)
            return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
        }
    }

    private func handle(_ setup: USBSetup, data: Data) -> Data? {
        switch (setup.requestType, setup.request, setup.index) {
        // The data interface has two alternate settings, the communications interface one.
        case (0x01, 0x0B, Self.dataInterface) where setup.value <= 1:
            select(UInt8(setup.value))
            return Data()
        case (0x81, 0x0A, Self.dataInterface):
            return Data([state.dataSetting])
        default:
            break
        }
        switch state.standard.handle(setup, endpoints: [Self.bulkIn, Self.bulkOut, Self.notification]) {
        case .data(let reply):
            // A new configuration has the data interface in its first setting (7.2).
            if (setup.requestType, setup.request) == (0x00, 0x09) { select(0) }
            return reply
        case .stall: return nil
        case .unhandled: break
        }
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            return descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF))
        // The class requests of the communications interface (6.2).
        case (0xA1, 0x80) where setup.index == Self.communicationsInterface:
            return Self.blockParameters
        case (0xA1, 0x85) where setup.index == Self.communicationsInterface:
            return Data(Self.le(UInt32(state.inputSize)))
        case (0x21, 0x86) where setup.index == Self.communicationsInterface:
            let size = data.count == 4 ? data.reversed().reduce(0) { $0 << 8 | Int($1) } : 0
            guard (2048...Self.blockSize).contains(size) else { return nil }
            state.inputSize = size
            return Data()
        case (0x21, 0x43) where setup.index == Self.communicationsInterface && setup.length == 0:
            state.packetFilter = setup.value
            return Data()
        default:
            return nil
        }
    }

    // Selecting the first setting returns the function to its defaults (7.2); selecting the second announces the
    // link, its speed first (7.1).
    private func select(_ setting: UInt8) {
        if setting == 0 {
            let standard = state.standard
            state = State()
            state.standard = standard
        } else {
            let rates = Self.le(Self.bitRate) + Self.le(Self.bitRate)
            state.notifications = [
                Data([0xA1, 0x2A, 0, 0, 0, 0, 8, 0] + rates), Data([0xA1, 0x00, 1, 0, 0, 0, 0, 0]),
            ]
        }
        state.dataSetting = setting
    }

    // The NTB Parameter Structure (6.2.1): 16-bit blocks, datagrams on 4-byte boundaries, any number of them.
    private static let blockParameters = Data(
        USBDescriptor.le(28) + USBDescriptor.le(1) + le(UInt32(blockSize)) + USBDescriptor.le(4) + USBDescriptor.le(0)
            + USBDescriptor.le(4) + USBDescriptor.le(0) + le(UInt32(blockSize)) + USBDescriptor.le(4)
            + USBDescriptor.le(0) + USBDescriptor.le(4) + USBDescriptor.le(0))

    // MARK: - Descriptors

    private func descriptor(type: UInt8, index: UInt8) -> Data? {
        let address = macAddress.description.uppercased().filter(\.isHexDigit)
        switch type {
        case 1: return Data(deviceDescriptor)
        case 2 where index == 0: return Data(configurationDescriptor(type: 2, packetSize: 512))
        // The fourth string is the address, as 12 hexadecimal digits (ECM 5.4); it also serves as the serial number.
        case 3:
            return USBDescriptor.string(
                index, of: [USBDescriptor.manufacturer, "OSMates Network Adapter", address, address])
        case 6: return Data([10, 6] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64, 1, 0])
        case 7 where index == 0: return Data(configurationDescriptor(type: 7, packetSize: 64))
        default: return nil
        }
    }

    // A high-speed device whose two interfaces an association descriptor makes one function.
    private var deviceDescriptor: [UInt8] {
        [18, 1] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64] + USBDescriptor.le(USBDescriptor.vendor)
            + USBDescriptor.le(Self.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]
    }

    // The communications interface with its functional descriptors and notification endpoint, then the data
    // interface without endpoints and with the bulk pair (5.2, 5.3, 7.4).
    private func configurationDescriptor(type: UInt8, packetSize: UInt16) -> [UInt8] {
        let association: [UInt8] = [8, 0x0B, 0, 2, 0x02, 0x0D, 0x00, 0]
        let communications: [UInt8] = [9, 4, 0, 0, 1, 0x02, 0x0D, 0x00, 0]
        let header: [UInt8] = [5, 0x24, 0x00] + USBDescriptor.le(0x0120)
        let union: [UInt8] = [5, 0x24, 0x06, 0, 1]
        // No statistics, multicast filters or wake patterns.
        let ethernet: [UInt8] =
            [13, 0x24, 0x0F, 4, 0, 0, 0, 0] + USBDescriptor.le(UInt16(Self.frameSize)) + [0, 0, 0]
        // Of the optional requests, SetEthernetPacketFilter alone.
        let ncm: [UInt8] = [6, 0x24, 0x1A] + USBDescriptor.le(0x0100) + [0x01]
        // 16-byte notifications, polled every 32 ms at either speed.
        let notification: [UInt8] = [7, 5, Self.notification, 3] + USBDescriptor.le(16) + [type == 2 ? 9 : 32]
        let idle: [UInt8] = [9, 4, 1, 0, 0, 0x0A, 0x00, 0x01, 0]
        let data: [UInt8] = [9, 4, 1, 1, 2, 0x0A, 0x00, 0x01, 0]
        let endpoints =
            [7, 5, Self.bulkIn, 2] + USBDescriptor.le(packetSize) + [0] + [7, 5, Self.bulkOut, 2]
            + USBDescriptor.le(packetSize) + [0]
        let function =
            association + communications + header + union + ethernet + ncm + notification + idle + data + endpoints
        return [9, type] + USBDescriptor.le(UInt16(9 + function.count)) + [2, 1, 0, 0x80, 50] + function
    }

    private static func le(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
