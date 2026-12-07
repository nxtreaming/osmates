import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// The virtio devices as a driver reaches them (VIRTIO 1.3): `virtio-pci` for the transport alone, its configuration
// space, BAR, common configuration and MSI-X table with a device that holds and returns chains; `virtio-net` with
// frames from the guest and from a fake link, control commands and the offloads' plans; `virtio-gpu` with control and
// cursor requests and the image the scanout shows. A program mixes what a driver does to any of them with what it
// does to the device; each input ends at the device's own barrier.
enum VirtioFuzz {
    static let memorySize = 4 << 20
    // The heap's last MiB is the GPU's backing; the others never take it.
    static let backing = VirtioDriver.base + UInt64(3 << 20)

    enum Common: Int, CaseIterable {
        case start, register, configuration, poke, notify, reset
    }

    // The driver's side of one input: the queues it set up, and the heap it has left.
    final class Driving {
        let driver = VirtioDriver(memorySize: VirtioFuzz.memorySize)
        let maximums: [UInt16]
        let offered: UInt64
        var queues = 0

        init(maximums: [UInt16], offered: UInt64) {
            self.maximums = maximums
            self.offered =
                offered | VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors
                | VirtioPCIFunction.eventIndex
        }

        var device: VirtioPCIFunction? { driver.device }

        func step(_ operation: Common, _ input: inout FuzzInput) {
            guard let device else { return }
            switch operation {
            case .start:
                let features: UInt64
                switch input.choice(3) {
                case 0: features = offered
                case 1: features = VirtioPCIFunction.version1
                default: features = input.integer(UInt64.self)
                }
                let sizes = maximums.map { min($0, UInt16(1) << input.choice(9)) }
                let vectors = input.flag()
                let ready = input.flag()
                driver.start(features: features, queueSizes: sizes, vectors: vectors, ready: ready)
                queues = maximums.count
            case .register:
                let offset: UInt64
                switch input.choice(7) {
                case 0: offset = UInt64(input.byte() % 0x40)
                case 1: offset = 0x1000
                case 2: offset = 0x2000 + UInt64(input.byte())
                case 3: offset = 0x3000 + UInt64(input.choice(maximums.count + 1)) * 4
                case 4: offset = 0x4000 + UInt64(input.byte())
                case 5: offset = 0x5000 + UInt64(input.byte() % 8)
                default: offset = UInt64(input.integer(UInt32.self)) % VirtioPCIFunction.structuresSize
                }
                let width = PlatformDeviceFuzz.width(&input)
                let (bar, start) = (driver.structuresBAR, driver.structures)
                if input.flag() {
                    device.writeBAR(bar, input.integer(UInt64.self), at: start + offset, width: width)
                } else {
                    _ = device.readBAR(bar, at: start + offset, width: width)
                }
            case .configuration:
                let offset = Int(input.integer(UInt16.self) & 0xFFF)
                let width = [1, 2, 4][input.choice(3)]
                if input.flag() {
                    device.writeConfiguration(UInt64(input.integer(UInt32.self)), at: offset, width: width)
                } else {
                    _ = device.readConfiguration(at: offset, width: width)
                }
            case .poke:
                let offset = Int(input.integer(UInt32.self)) % VirtioFuzz.memorySize
                let bytes = input.bytes(upTo: min(64, VirtioFuzz.memorySize - offset))
                driver.memory.write(Data(bytes), at: VirtioDriver.base + UInt64(offset))
            case .notify:
                driver.notify(input.choice(maximums.count + 1))
            case .reset:
                if input.flag() {
                    driver.setCommon(0x14, 0, width: 1)
                } else {
                    device.reset()
                }
                queues = 0
            }
        }

        // A chain of readable buffers and room for the device, made available on `queue` once the driver set it up
        // and while the heap has room, then the notification. False when it could not.
        @discardableResult
        func post(on queue: Int, readable: [[UInt8]], writable: [Int], indirect: Bool, notify: Bool = true) -> Bool {
            let total = readable.reduce(0) { $0 + $1.count + 16 } + writable.reduce(0) { $0 + $1 + 16 }
            let room = driver.available - (1 << 20)
            guard queue < queues, !readable.isEmpty || !writable.isEmpty, total + 64 * 16 <= room else { return false }
            driver.post(
                on: queue, readable: readable.map(driver.buffer), writable: writable.map(driver.room),
                indirect: indirect)
            if notify { driver.notify(queue) }
            return true
        }
    }

    // An operation of any driver's, or one of the device's own.
    static func pick(_ input: inout FuzzInput, specific count: Int) -> (Common?, Int) {
        let picked = input.choice(Common.allCases.count + count)
        return picked < Common.allCases.count ? (Common.allCases[picked], 0) : (nil, picked - Common.allCases.count)
    }

    struct Program {
        var program = FuzzProgram()
        let specific: Int

        mutating func common(_ operation: Common) {
            program.choice(operation.rawValue, of: Common.allCases.count + specific)
        }

        mutating func specific(_ index: Int) {
            program.choice(Common.allCases.count + index, of: Common.allCases.count + specific)
        }

        // The offered features, the queues at the sizes given as powers of 2, MSI-X or not, and DRIVER_OK.
        mutating func start(sizes: [Int], vectors: Bool = false) {
            common(.start)
            program.choice(0, of: 3)
            for size in sizes { program.choice(size.trailingZeroBitCount, of: 9) }
            program.flag(vectors)
            program.flag(true)
        }

        mutating func register(_ kind: Int, _ argument: UInt8, write value: UInt64?, width: Int = 4) {
            common(.register)
            program.choice(kind, of: 7)
            if [0, 2, 4, 5].contains(kind) { program.byte(argument) }
            if kind == 3 { program.byte(argument) }
            program.choice(PlatformDeviceFuzz.widths.firstIndex(of: width) ?? 2, of: 4)
            program.flag(value != nil)
            if let value { program.integer(value) }
        }
    }

    // MARK: - virtio-pci

    // A device of two queues that takes chains when notified and holds them until the target returns them, as a
    // device that works off the vCPU threads does, and 16 bytes of its own configuration.
    final class TransportDevice: VirtioPCIFunction, @unchecked Sendable {
        // `held` and `configuration` are guarded by `deviceLock`.
        private var held: [(queue: Int, chain: Virtqueue.Chain)] = []
        private var configuration = [UInt8](repeating: 0, count: 16)

        init(memory: GuestMemory, driver: VirtioDriver) {
            let sender = driver.interruptSender
            super.init(
                memory: memory, deviceType: 0x3F, classCode: 0xFF_0000, features: 1 << 0 | 1 << 3,
                queueSizes: [8, 64], interruptLine: sender.line, sendMessage: sender.message)
        }

        override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
            Self.read(configuration, at: offset, width: width)
        }

        override func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {
            for index in 0..<width where Int(offset) + index < configuration.count {
                configuration[Int(offset) + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
            }
        }

        override func process(queue index: Int) {
            do {
                held += try queues[index].takeAvailable(from: memory).map { (index, $0) }
            } catch {
                needsReset()
            }
        }

        override func resetDeviceSpecific() {
            held = []
        }

        // Returns up to `count` held chains with `written` bytes each, as far as their room goes.
        func finish(_ count: Int, written: Int) {
            let resets = deviceLock.withLock { self.resets }
            _ = unlessReset(since: resets) {
                let done = held.prefix(count)
                held.removeFirst(done.count)
                for (queue, chain) in done {
                    let bytes = Data(repeating: 0xAB, count: min(written, chain.writableLength))
                    complete(chain, written: Virtqueue.write(bytes, into: chain, of: memory), on: queue)
                }
            }
        }

        func change() {
            deviceLock.withLock { announceConfigurationChange() }
        }

        // What a snapshot keeps of the transport, into a device that has not run; the held chains are the device's.
        func restored(into copy: TransportDevice) {
            let saved = deviceLock.withLock { capturedTransport() }
            do {
                try copy.deviceLock.withLock { try copy.restoreTransport(saved, device: "the fuzzed device") }
            } catch {
                fatalError("virtio-pci: a transport the device saved did not restore: \(error)")
            }
            copy.resumeTransport()
        }
    }

    enum TransportOperation: Int, CaseIterable {
        case post, finish, change, quiesce, restore
    }

    static let pci = FuzzTarget(
        name: "virtio-pci", maximumSize: 4096,
        words: [
            VirtioDriver.base, VirtioDriver.base + UInt64(memorySize) - 16, 0xFFFF, 0x8000, 0x4000, 0x3000,
            VirtioPCIFunction.version1, 1 << 34,
        ],
        seeds: pciSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let driving = Driving(maximums: [8, 64], offered: 1 << 0 | 1 << 3)
        var device = TransportDevice(memory: driving.driver.memory, driver: driving.driver)
        driving.driver.attach(device)
        defer { device.stop() }
        while !input.isExhausted {
            let (common, specific) = pick(&input, specific: TransportOperation.allCases.count)
            if let common {
                driving.step(common, &input)
                continue
            }
            switch TransportOperation.allCases[specific] {
            case .post:
                let queue = input.choice(3)
                let readable = (0..<input.choice(3)).map { _ in input.bytes(upTo: 256) }
                let writable = (0..<input.choice(3)).map { _ in Int(input.integer(UInt16.self) % 4096) + 1 }
                driving.post(on: queue, readable: readable, writable: writable, indirect: input.flag())
            case .finish:
                device.finish(Int(input.byte() % 8) + 1, written: Int(input.integer(UInt16.self)))
            case .change:
                device.change()
            case .quiesce:
                if input.flag() { device.quiesceTransport() } else { device.resumeTransport() }
            case .restore:
                let copy = TransportDevice(memory: driving.driver.memory, driver: driving.driver)
                device.restored(into: copy)
                device.stop()
                device = copy
                driving.driver.takeUp(copy)
            }
        }
    }

    static var pciSeeds: [FuzzSeed] {
        let specific = TransportOperation.allCases.count
        func post(_ program: inout Program, queue: Int, readable: [[UInt8]], writable: [UInt16], indirect: Bool) {
            program.specific(TransportOperation.post.rawValue)
            program.program.choice(queue, of: 3)
            program.program.choice(readable.count, of: 3)
            for buffer in readable { program.program.bytes(buffer) }
            program.program.choice(writable.count, of: 3)
            for room in writable { program.program.integer(room - 1) }
            program.program.flag(indirect)
        }

        // A driver with MSI-X: chains on both queues, returned, a configuration change, the PCI_CFG window.
        var messages = Program(specific: specific)
        messages.start(sizes: [8, 64], vectors: true)
        post(&messages, queue: 0, readable: [[1, 2, 3, 4]], writable: [64], indirect: false)
        post(&messages, queue: 1, readable: [Array(repeating: 9, count: 32)], writable: [16, 48], indirect: true)
        messages.specific(TransportOperation.finish.rawValue)
        messages.program.byte(1)
        messages.program.integer(UInt16(40))
        messages.specific(TransportOperation.change.rawValue)
        messages.register(4, 0x0C, write: 1)
        messages.register(5, 0, write: nil)
        messages.register(4, 0x0C, write: 0)
        messages.specific(TransportOperation.restore.rawValue)
        post(&messages, queue: 1, readable: [], writable: [128], indirect: false)
        messages.specific(TransportOperation.finish.rawValue)
        messages.program.byte(7)
        messages.program.integer(UInt16(128))

        // A driver without MSI-X, through INTx and the ISR status, which asks a feature the device lacks, then
        // resets, with the device's configuration and a quiesced notification.
        var legacy = Program(specific: specific)
        legacy.start(sizes: [4, 16])
        post(&legacy, queue: 0, readable: [], writable: [8], indirect: false)
        legacy.specific(TransportOperation.quiesce.rawValue)
        legacy.program.flag(true)
        legacy.specific(TransportOperation.finish.rawValue)
        legacy.program.byte(0)
        legacy.program.integer(UInt16(8))
        legacy.specific(TransportOperation.restore.rawValue)
        legacy.register(1, 0, write: nil, width: 1)
        legacy.register(2, 4, write: 0xFFFF_FFFF)
        legacy.register(2, 0, write: nil, width: 8)
        legacy.register(0, 0x14, write: 0, width: 1)
        legacy.register(0, 0x14, write: 3, width: 1)
        legacy.register(0, 0x08, write: 1)
        legacy.register(0, 0x0C, write: 1 | 4)
        legacy.register(0, 0x14, write: 11, width: 1)
        legacy.register(0, 0x14, write: nil, width: 1)
        legacy.specific(TransportOperation.restore.rawValue)

        return [FuzzSeed("msi-x", messages.program.bytes), FuzzSeed("intx-and-reset", legacy.program.bytes)]
    }

    // MARK: - virtio-net

    // The network: frames the device writes are checked as they come, and frames wait for it to read.
    final class Link: Sendable {
        private struct State {
            var waiting: [[UInt8]] = []
            var readable: (@Sendable () -> Void)?
        }

        private let state = Mutex(State())

        var link: HypervisorEngine.NetworkLink {
            HypervisorEngine.NetworkLink(
                maximumFrameSize: VirtioNet.largestFrame,
                write: { frames in
                    for frame in frames
                    where frame.count > FrameHeaders.ethernetHeaderLength
                        + FrameHeaders.tagLength + VirtioNet.mtu || frame.count < FrameHeaders.ethernetHeaderLength
                    {
                        fatalError("virtio-net: the device sent the network a frame of \(frame.count) bytes")
                    }
                },
                read: { [self] buffers in
                    state.withLock { state in
                        let frames = state.waiting.prefix(buffers.count)
                        state.waiting.removeFirst(frames.count)
                        return zip(frames, buffers).map { frame, buffer in
                            let count = min(frame.count, buffer.count)
                            buffer.copyBytes(from: frame.prefix(count))
                            return count
                        }
                    }
                },
                onReadable: { [self] handler in state.withLock { $0.readable = handler } }, stop: {})
        }

        func arrive(_ frames: [[UInt8]]) {
            let handler = state.withLock { state in
                state.waiting += frames
                return state.readable
            }
            handler?()
        }
    }

    // An Ethernet frame as a guest or the network sends one: TCP or UDP over IPv4 or IPv6, with or without a tag, of a
    // payload up to what TSO takes, or bytes as they are; then up to two bytes changed anywhere.
    static let payloads = [0, 1, 100, 1448, 1460, 1500, 3000, 9000, 20_000, 64_000]

    static func frame(_ input: inout FuzzInput) -> [UInt8] {
        var frame: [UInt8]
        let ipv6 = input.flag()
        switch input.choice(3) {
        case 0:
            let length =
                input.flag() ? payloads[input.choice(payloads.count)] : Int(input.integer(UInt16.self)) % 64_000
            var segment = TestFrames.TCP(payload: TestFrames.payload(length))
            segment.flags = input.byte()
            segment.sequence = input.integer(UInt32.self)
            segment.options = input.flag() ? TestFrames.timestamp : []
            frame = TestFrames.tcp(segment, ipv6: ipv6, tagged: input.flag(), checksum: input.flag())
        case 1:
            let length =
                input.flag() ? payloads[input.choice(payloads.count)] : Int(input.integer(UInt16.self)) % 64_000
            frame = TestFrames.udp(TestFrames.payload(length), ipv6: ipv6, checksum: input.flag())
        default:
            frame = input.bytes(upTo: 2048)
        }
        for _ in 0..<input.choice(3) where !frame.isEmpty {
            frame[Int(input.integer(UInt16.self)) % frame.count] = input.byte()
        }
        return frame
    }

    // A header that asks for what the frame needs, or fields as they come.
    static func header(_ input: inout FuzzInput, for frame: [UInt8]) -> [UInt8] {
        guard input.flag() else {
            return TestFrames.header(
                flags: input.byte(), gso: input.byte(), headerLength: input.integer(UInt16.self),
                segmentSize: input.integer(UInt16.self), start: input.integer(UInt16.self),
                offset: input.integer(UInt16.self))
        }
        let network = frame.count >= 14 && frame[12] == 0x81 ? 18 : 14
        let ipv6 = frame.count > network - 2 && frame[network - 2] == 0x86
        let transport = network + (ipv6 ? 40 : 20)
        let isTCP = frame.count > transport && frame[network + (ipv6 ? 6 : 9)] == 6
        let segmentSize = [UInt16(536), 1448, 1460, 1, 0][input.choice(5)]
        let gso: UInt8 = input.flag() && isTCP ? (ipv6 ? 4 : 1) : 0
        return TestFrames.header(
            flags: 1, gso: gso, headerLength: UInt16(transport + 32), segmentSize: segmentSize,
            start: UInt16(transport), offset: isTCP ? 16 : 6)
    }

    enum NetworkOperation: Int, CaseIterable {
        case transmit, control, receive, arrive, drain, plans, restore
    }

    static let receiveRooms = [1526, 4096, 65562, 12, 0]
    static let mac: MACAddress = {
        guard let mac = MACAddress(bytes: TestFrames.guest) else { fatalError("virtio-net: no MAC address") }
        return mac
    }()

    static let network = FuzzTarget(
        name: "virtio-net", maximumSize: 4096,
        words: [1500, 1514, 1518, 65535, 65550, 0x0800, 0x86DD, 0x8100, 1448, 1460, 54, 74],
        seeds: networkSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let link = Link()
        let driving = Driving(maximums: [256, 256, 256], offered: VirtioNet.features)
        let sender = driving.driver.interruptSender
        func makeDevice() -> VirtioNet {
            VirtioNet(
                memory: driving.driver.memory, macAddress: mac, link: link.link,
                linkDownTime: .milliseconds(1), interruptLine: sender.line, sendMessage: sender.message)
        }
        var device = makeDevice()
        driving.driver.attach(device)
        defer { device.stop() }
        while !input.isExhausted {
            let (common, specific) = pick(&input, specific: NetworkOperation.allCases.count)
            if let common {
                driving.step(common, &input)
                continue
            }
            switch NetworkOperation.allCases[specific] {
            case .transmit:
                let sent = frame(&input)
                let chain = header(&input, for: sent) + sent
                // In up to three buffers, as NetKVM and Linux split a header, its frame's headers and its payload.
                let cuts = (0..<input.choice(3)).map { _ in Int(input.integer(UInt16.self)) % max(1, chain.count) }
                let bounds = [0] + Set(cuts).sorted().filter { $0 > 0 } + [chain.count]
                let parts = zip(bounds, bounds.dropFirst()).map { Array(chain[$0..<$1]) }
                driving.post(on: 1, readable: parts, writable: [], indirect: input.flag())
            case .control:
                let command =
                    input.flag()
                    ? [5, 0] + withUnsafeBytes(of: input.integer(UInt64.self).littleEndian, Array.init)
                    : input.bytes(upTo: 64)
                driving.post(on: 2, readable: [command], writable: [1], indirect: input.flag())
            case .receive:
                let indirect = input.flag()
                for _ in 0...input.choice(8) {
                    let room =
                        input.flag()
                        ? receiveRooms[input.choice(receiveRooms.count)] : Int(input.integer(UInt16.self))
                    driving.post(on: 0, readable: [], writable: [max(room, 1)], indirect: indirect, notify: false)
                }
                if driving.queues > 0 { driving.driver.notify(0) }
            case .arrive:
                link.arrive((0...input.choice(4)).map { _ in frame(&input) })
            case .drain:
                device.drain()
            case .plans:
                plans(&input)
            case .restore:
                device.quiesce()
                guard case .network(var saved) = device.capture() else {
                    fatalError("virtio-net: another device's state")
                }
                // A receive buffer whose descriptors the guest changed after the device took it is refused (ADR-0103
                // point 9); the rest of the state restores.
                saved.receiveHeads.removeAll { head in
                    device.deviceLock.withLock {
                        (try? device.queues[0].heldChain(from: head, in: driving.driver.memory)) == nil
                    }
                }
                let restored = makeDevice()
                do {
                    try restored.restore(.network(saved))
                } catch {
                    fatalError("virtio-net: a state the device saved did not restore: \(error)")
                }
                device.stop()
                device = restored
                driving.driver.takeUp(restored)
                restored.resume()
            }
        }
    }

    // The offloads' decisions alone: what a sent frame becomes, and what the driver gets of a frame from the network.
    static func plans(_ input: inout FuzzInput) {
        var bytes = frame(&input)
        let parsed = header(&input, for: bytes).withUnsafeBytes { NetHeader($0) }
        let features = input.flag() ? VirtioNet.features : input.integer(UInt64.self)
        let receiving = input.flag()
        bytes.withUnsafeMutableBytes { bytes in
            let plan =
                receiving
                ? segments(of: VirtioNet.plan(receiving: bytes, offloads: features))
                : segments(of: VirtioNet.plan(transmitting: bytes, header: parsed, features: features))
            guard let plan else { return }
            withUnsafeTemporaryAllocation(byteCount: plan.segmentLength, alignment: 16) { room in
                for index in 0..<plan.count {
                    let length = plan.write(index, into: room)
                    guard length <= plan.segmentLength else { fatalError("virtio-net: a segment past its room") }
                    guard
                        receiving
                            || length <= FrameHeaders.tagLength + FrameHeaders.ethernetHeaderLength + VirtioNet.mtu
                    else { fatalError("virtio-net: a segment longer than the MTU") }
                }
            }
        }
    }

    static func segments(of plan: VirtioNet.TransmitPlan) -> TCPSegments? {
        guard case .segment(let segments) = plan else { return nil }
        return segments
    }

    static func segments(of plan: VirtioNet.ReceivePlan) -> TCPSegments? {
        guard case .segment(let segments) = plan else { return nil }
        return segments
    }

    static var networkSeeds: [FuzzSeed] {
        let specific = NetworkOperation.allCases.count
        func tcp(_ program: inout Program, payload: Int, ipv6: Bool, tagged: Bool = false) {
            program.program.flag(ipv6)
            program.program.choice(0, of: 3)
            program.program.flag(true)
            program.program.choice(payloads.firstIndex(of: payload) ?? 0, of: payloads.count)
            program.program.byte(0x18)
            program.program.integer(UInt32(1000))
            program.program.flag(true)
            program.program.flag(tagged)
            program.program.flag(false)
            program.program.choice(0, of: 3)
        }

        // Linux: everything offered, a TSO send over IPv4 and IPv6, offloads changed, receive buffers, then a
        // coalesced frame from the network that the driver gets whole.
        var linux = Program(specific: specific)
        linux.start(sizes: [256, 256, 256])
        linux.specific(NetworkOperation.transmit.rawValue)
        tcp(&linux, payload: 9000, ipv6: false)
        linux.program.flag(true)
        linux.program.choice(1, of: 5)
        linux.program.flag(true)
        linux.program.choice(0, of: 3)
        linux.program.flag(true)
        linux.specific(NetworkOperation.transmit.rawValue)
        tcp(&linux, payload: 3000, ipv6: true, tagged: true)
        linux.program.flag(true)
        linux.program.choice(2, of: 5)
        linux.program.flag(true)
        linux.program.choice(1, of: 3)
        linux.program.integer(UInt16(60))
        linux.program.flag(false)
        linux.specific(NetworkOperation.control.rawValue)
        linux.program.flag(true)
        linux.program.integer(UInt64(VirtioNet.Feature.guestChecksum | VirtioNet.Feature.guestTSO4))
        linux.program.flag(false)
        linux.specific(NetworkOperation.receive.rawValue)
        linux.program.flag(false)
        linux.program.choice(3, of: 9)
        for _ in 0..<4 {
            linux.program.flag(true)
            linux.program.choice(2, of: receiveRooms.count)
        }
        linux.specific(NetworkOperation.arrive.rawValue)
        linux.program.choice(1, of: 5)
        tcp(&linux, payload: 20_000, ipv6: false)
        linux.program.flag(false)
        linux.program.choice(1, of: 3)
        linux.program.flag(true)
        linux.program.choice(1, of: payloads.count)
        linux.program.flag(true)
        linux.program.choice(0, of: 3)
        linux.specific(NetworkOperation.drain.rawValue)
        linux.specific(NetworkOperation.restore.rawValue)

        // NetKVM: no mergeable buffers, small receive buffers in pages, a large frame cut into segments for them.
        var netkvm = Program(specific: specific)
        netkvm.common(.start)
        netkvm.program.choice(2, of: 3)
        netkvm.program.integer(
            VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors | VirtioNet.Feature.checksum
                | VirtioNet.Feature.guestChecksum | VirtioNet.Feature.hostTSO4 | VirtioNet.Feature.controlQueue)
        for _ in 0..<3 { netkvm.program.choice(8, of: 9) }
        netkvm.program.flag(true)
        netkvm.program.flag(true)
        netkvm.specific(NetworkOperation.receive.rawValue)
        netkvm.program.flag(true)
        netkvm.program.choice(7, of: 9)
        for _ in 0..<8 {
            netkvm.program.flag(true)
            netkvm.program.choice(0, of: receiveRooms.count)
        }
        netkvm.specific(NetworkOperation.arrive.rawValue)
        netkvm.program.choice(0, of: 5)
        tcp(&netkvm, payload: 9000, ipv6: false)
        netkvm.specific(NetworkOperation.drain.rawValue)
        netkvm.specific(NetworkOperation.plans.rawValue)
        tcp(&netkvm, payload: 20_000, ipv6: true)
        netkvm.program.flag(true)
        netkvm.program.choice(2, of: 5)
        netkvm.program.flag(true)
        netkvm.program.flag(true)
        netkvm.program.flag(false)

        return [FuzzSeed("linux", linux.program.bytes), FuzzSeed("netkvm", netkvm.program.bytes)]
    }

    // MARK: - virtio-gpu

    enum Request {
        static let types: [UInt32] = [
            0x0100, 0x0101, 0x0102, 0x0103, 0x0104, 0x0105, 0x0106, 0x0107, 0x010A, 0x0300, 0x0301,
        ]
        static let formats: [UInt32] = [1, 2, 3, 4, 67, 68, 121, 134, 0, 5]
        static let sides: [UInt32] = [1, 2, 64, 640, 800, 1280, 4096, 16384, 0, 0x8000_0000, 0xFFFF_FFFF]
    }

    enum GraphicsOperation: Int, CaseIterable {
        case request, fill, finish, preferred, clear, image, restore
    }

    static let preferredSizes = [(1280, 800), (1920, 1200), (640, 480), (3840, 2160)]

    static func side(_ input: inout FuzzInput) -> UInt32 {
        switch input.choice(3) {
        case 0: Request.sides[input.choice(Request.sides.count)]
        case 1: UInt32(input.integer(UInt16.self))
        default: input.integer(UInt32.self)
        }
    }

    static func identifier(_ input: inout FuzzInput) -> UInt32 {
        input.flag() ? UInt32(input.choice(4)) : input.integer(UInt32.self)
    }

    // A command's fields as the input gives them, after its 24-byte header.
    static func request(_ input: inout FuzzInput) -> [UInt8] {
        let type = input.flag() ? Request.types[input.choice(Request.types.count)] : input.integer(UInt32.self)
        let fenced = input.flag()
        var words = [type, fenced ? 1 : 0] + [input.integer(UInt32.self), 0, 0, 0]
        func rectangle() {
            words += [side(&input) % 4097, side(&input) % 4097, side(&input), side(&input)]
        }
        switch type {
        case 0x0101:
            words += [identifier(&input)]
            words += [input.flag() ? Request.formats[input.choice(Request.formats.count)] : input.integer(UInt32.self)]
            words += [side(&input), side(&input)]
        case 0x0102, 0x0107:
            words += [identifier(&input), 0]
        case 0x0103:
            rectangle()
            words += [input.flag() ? 0 : input.integer(UInt32.self), identifier(&input)]
        case 0x0104:
            rectangle()
            words += [identifier(&input), 0]
        case 0x0105:
            rectangle()
            let offset = input.flag() ? UInt64(input.integer(UInt16.self)) * 4 : input.integer(UInt64.self)
            words += [UInt32(truncatingIfNeeded: offset), UInt32(truncatingIfNeeded: offset >> 32)]
            words += [identifier(&input), 0]
        case 0x0106:
            let count = input.choice(5)
            words += [identifier(&input), input.flag() ? UInt32(count) : input.integer(UInt32.self)]
            for _ in 0..<count {
                let address: UInt64
                switch input.choice(3) {
                case 0: address = backing + UInt64(input.integer(UInt16.self)) * 16 % (1 << 20)
                case 1: address = VirtioDriver.base + UInt64(memorySize) - UInt64(input.integer(UInt16.self))
                default: address = input.integer(UInt64.self)
                }
                let length = input.flag() ? UInt32(input.choice(65)) * 4096 : input.integer(UInt32.self)
                words += [UInt32(truncatingIfNeeded: address), UInt32(truncatingIfNeeded: address >> 32), length, 0]
            }
        case 0x010A:
            words += [input.flag() ? 0 : input.integer(UInt32.self), 0]
        case 0x0300, 0x0301:
            words += [0, input.integer(UInt32.self), input.integer(UInt32.self), 0, identifier(&input)]
            words += [UInt32(input.byte() % 64), UInt32(input.byte() % 64), 0]
        default:
            words += (0..<input.choice(8)).map { _ in input.integer(UInt32.self) }
        }
        var bytes = words.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
        if input.flag() { bytes = Array(bytes.prefix(Int(input.byte()))) }
        return bytes
    }

    static let graphics = FuzzTarget(
        name: "virtio-gpu", maximumSize: 4096,
        words: [0x0101, 0x0106, 0x0105, 4096, 16384, 0x8000_0000, 0xFFFF_FFFF, UInt64(VirtioGPU.resourceLimit)],
        seeds: graphicsSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let driving = Driving(maximums: [256, 256], offered: VirtioGPU.edidFeature)
        let sender = driving.driver.interruptSender
        // Four scanouts, so that every scanout id the guest names is read (ADR-0188).
        func makeDevice() -> VirtioGPU {
            VirtioGPU(
                memory: driving.driver.memory, width: 1280, height: 800, scanouts: 4, interruptLine: sender.line,
                sendMessage: sender.message)
        }
        var device = makeDevice()
        driving.driver.attach(device)
        defer {
            device.finishWork()
            _ = device.image()
            device.stop()
        }
        while !input.isExhausted {
            let (common, specific) = pick(&input, specific: GraphicsOperation.allCases.count)
            if let common {
                driving.step(common, &input)
                continue
            }
            switch GraphicsOperation.allCases[specific] {
            case .request:
                let queue = input.choice(2)
                let command = request(&input)
                let room = input.flag() ? 1056 : Int(input.integer(UInt16.self) % 2048) + 1
                driving.post(on: queue, readable: [command], writable: [room], indirect: input.flag())
            case .fill:
                let offset = UInt64(input.integer(UInt16.self)) * 16 % (1 << 20)
                let byte = input.byte()
                let count = Int(input.integer(UInt16.self))
                driving.driver.memory.write(
                    Data(repeating: byte, count: min(count, (1 << 20) - Int(offset))), at: backing + offset)
            case .finish:
                device.finishWork()
            case .preferred:
                let size = preferredSizes[input.choice(preferredSizes.count)]
                _ = device.setPreferredSize(width: size.0, height: size.1, scanout: input.choice(4))
            case .clear:
                device.writeBAR(0, UInt64(input.byte()), at: 0x2004, width: 4)
            case .image:
                device.finishWork()
                _ = device.image(of: input.choice(4))
            case .restore:
                device.quiesce()
                let restored = makeDevice()
                do {
                    try restored.restore(device.capture())
                } catch {
                    fatalError("virtio-gpu: a state the device saved did not restore: \(error)")
                }
                device.stop()
                device = restored
                driving.driver.takeUp(restored)
                restored.resume()
            }
        }
    }

    static var graphicsSeeds: [FuzzSeed] {
        let specific = GraphicsOperation.allCases.count
        func request(_ program: inout Program, queue: Int = 0, _ write: (inout FuzzProgram) -> Void) {
            program.specific(GraphicsOperation.request.rawValue)
            program.program.choice(queue, of: 2)
            write(&program.program)
            program.program.flag(false)
            program.program.flag(true)
            program.program.flag(false)
        }
        func header(_ program: inout FuzzProgram, _ type: UInt32) {
            program.flag(true)
            program.choice(Request.types.firstIndex(of: type) ?? 0, of: Request.types.count)
            program.flag(true)
            program.integer(UInt32(7))
        }
        func side(_ program: inout FuzzProgram, _ value: UInt32) {
            if let index = Request.sides.firstIndex(of: value) {
                program.choice(0, of: 3)
                program.choice(index, of: Request.sides.count)
            } else {
                program.choice(1, of: 3)
                program.integer(UInt16(value))
            }
        }
        func rectangle(_ program: inout FuzzProgram, _ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32) {
            for value in [x, y, width, height] { side(&program, value) }
        }
        func id(_ program: inout FuzzProgram, _ value: Int) {
            program.flag(true)
            program.choice(value, of: 4)
        }

        // viogpudo and Linux's virtio-gpu: display info and EDID, a 64 by 32 framebuffer backed by two entries, set
        // on the scanout, filled, transferred row by row and whole, flushed, a cursor of its own, then the picture.
        var desktop = Program(specific: specific)
        desktop.start(sizes: [256, 16], vectors: true)
        request(&desktop) { header(&$0, 0x0100) }
        request(&desktop) { program in
            header(&program, 0x010A)
            program.flag(true)
        }
        request(&desktop) { program in
            header(&program, 0x0101)
            id(&program, 1)
            program.flag(true)
            program.choice(1, of: Request.formats.count)
            side(&program, 64)
            side(&program, 32)
        }
        request(&desktop) { program in
            header(&program, 0x0106)
            program.choice(2, of: 5)
            id(&program, 1)
            program.flag(true)
            for offset in [UInt16(0), 256] {
                program.choice(0, of: 3)
                program.integer(offset)
                program.flag(true)
                program.choice(1, of: 65)
            }
        }
        desktop.specific(GraphicsOperation.fill.rawValue)
        desktop.program.integer(UInt16(0))
        desktop.program.byte(0x7F)
        desktop.program.integer(UInt16(8192))
        request(&desktop) { program in
            header(&program, 0x0103)
            rectangle(&program, 0, 0, 64, 32)
            program.flag(true)
            id(&program, 1)
        }
        request(&desktop) { program in
            header(&program, 0x0105)
            rectangle(&program, 2, 1, 16, 8)
            program.flag(true)
            program.integer(UInt16(66))
            id(&program, 1)
        }
        request(&desktop) { program in
            header(&program, 0x0105)
            rectangle(&program, 0, 0, 64, 32)
            program.flag(true)
            program.integer(UInt16(0))
            id(&program, 1)
        }
        request(&desktop) { program in
            header(&program, 0x0104)
            rectangle(&program, 0, 0, 64, 32)
            id(&program, 1)
        }
        request(&desktop) { program in
            header(&program, 0x0101)
            id(&program, 2)
            program.flag(true)
            program.choice(0, of: Request.formats.count)
            side(&program, 64)
            side(&program, 64)
        }
        request(&desktop, queue: 1) { program in
            header(&program, 0x0300)
            program.integer(UInt32(10))
            program.integer(UInt32(20))
            id(&program, 2)
            program.byte(1)
            program.byte(1)
        }
        desktop.specific(GraphicsOperation.image.rawValue)
        desktop.specific(GraphicsOperation.preferred.rawValue)
        desktop.program.choice(1, of: preferredSizes.count)
        desktop.specific(GraphicsOperation.clear.rawValue)
        desktop.program.byte(1)
        desktop.specific(GraphicsOperation.restore.rawValue)
        desktop.specific(GraphicsOperation.image.rawValue)

        // Requests a driver should not send: a resource too large to hold, a backing outside RAM, a transfer past the
        // backing, a scanout outside its resource, an unknown command, a request cut short.
        var refused = Program(specific: specific)
        refused.start(sizes: [64, 64])
        request(&refused) { program in
            header(&program, 0x0101)
            id(&program, 3)
            program.flag(true)
            program.choice(2, of: Request.formats.count)
            side(&program, 16384)
            side(&program, 16384)
        }
        request(&refused) { program in
            header(&program, 0x0101)
            id(&program, 1)
            program.flag(true)
            program.choice(1, of: Request.formats.count)
            side(&program, 4096)
            side(&program, 16)
        }
        request(&refused) { program in
            header(&program, 0x0106)
            program.choice(1, of: 5)
            id(&program, 1)
            program.flag(true)
            program.choice(1, of: 3)
            program.integer(UInt16(8))
            program.flag(true)
            program.choice(2, of: 65)
        }
        request(&refused) { program in
            header(&program, 0x0105)
            rectangle(&program, 0, 0, 4096, 16)
            program.flag(true)
            program.integer(UInt16(0))
            id(&program, 1)
        }
        request(&refused) { program in
            header(&program, 0x0103)
            rectangle(&program, 4000, 0, 640, 16)
            program.flag(true)
            id(&program, 1)
        }
        request(&refused) { program in
            program.flag(false)
            program.integer(UInt32(0x0207))
            program.flag(false)
            program.integer(UInt32(0))
            program.choice(2, of: 8)
            program.integer(UInt32(1))
            program.integer(UInt32(2))
        }

        return [FuzzSeed("desktop", desktop.program.bytes), FuzzSeed("refused", refused.program.bytes)]
    }
}
