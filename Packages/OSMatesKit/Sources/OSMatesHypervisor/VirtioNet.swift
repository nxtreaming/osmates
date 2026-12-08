import Foundation
import OSMatesDomain
import Synchronization

// A virtio network device (VIRTIO 1.3, 5.1, whose section numbers these are) with a receive, a transmit and a control
// queue, on the link the composition root gives the machine (ADR-0042). A doorbell on the receive or the transmit
// queue only schedules its work, which runs on a queue of its own for each direction and works on copies in host
// memory, with `deviceLock` held only for the queues and to move frames between those copies and guest memory. The
// control queue's commands need no link, and are answered on the vCPU thread that rang: a driver waits for the answer.
final class VirtioNet: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    // `link`, `isLinkUp`, `linkChanges`, `guestOffloads` and `receiveBuffers` are guarded by `deviceLock`; `pool`,
    // `segmentBuffer`, `pending` and `listening` belong to `receiveQueue`, and `scheduled` guards itself.

    enum Feature {
        static let checksum: UInt64 = 1 << 0
        static let guestChecksum: UInt64 = 1 << 1
        static let controlGuestOffloads: UInt64 = 1 << 2
        static let mac: UInt64 = 1 << 5
        static let guestTSO4: UInt64 = 1 << 7
        static let guestTSO6: UInt64 = 1 << 8
        static let hostTSO4: UInt64 = 1 << 11
        static let hostTSO6: UInt64 = 1 << 12
        static let mergeableBuffers: UInt64 = 1 << 15
        static let status: UInt64 = 1 << 16
        static let controlQueue: UInt64 = 1 << 17
    }

    static let features =
        Feature.checksum | Feature.guestChecksum | Feature.controlGuestOffloads | Feature.mac | Feature.guestTSO4
        | Feature.guestTSO6 | Feature.hostTSO4 | Feature.hostTSO6 | Feature.mergeableBuffers | Feature.status
        | Feature.controlQueue
    // What VIRTIO_NET_CTRL_GUEST_OFFLOADS_SET may turn on and off, of what the driver took (5.1.6.5.8.1).
    static let guestOffloadFeatures = Feature.guestChecksum | Feature.guestTSO4 | Feature.guestTSO6
    static let queueSize: UInt16 = 256
    // The device offers no VIRTIO_NET_F_MTU, so the MTU is Ethernet's.
    static let mtu = 1500
    // The largest frame of 5.1.6.3, a 64 KiB packet behind an Ethernet header, and with an 802.1Q tag.
    static let largestFrame = 65550 + FrameHeaders.tagLength
    // Bounds the work one large send asks of the worker.
    static let segmentLimit = 1024
    static let receiveBatch = 64

    private enum Queue {
        static let receive = 0
        static let transmit = 1
        static let control = 2
    }

    private let macAddress: MACAddress
    private let linkDownTime: DispatchTimeInterval
    private var link: HypervisorEngine.NetworkLink
    private var isLinkUp = true
    private var linkChanges = 0
    private var guestOffloads: UInt64 = 0
    private var receiveBuffers: [Virtqueue.Chain] = []
    // A restored device takes its link down and up once its machine runs.
    private var linkReturns = false
    private let scheduled = Mutex((transmit: false, receive: false))
    private let transmitQueue = DispatchQueue(label: "com.osmates.hypervisor.virtio-net.transmit")
    // A pass the link schedules, not a vCPU, runs at the vCPUs' QoS too (ADR-0070).
    private let receiveQueue = DispatchQueue(label: "com.osmates.hypervisor.virtio-net.receive", qos: .userInitiated)
    private var pool: [UnsafeMutableRawBufferPointer] = []
    private var segmentBuffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)
    private var pending: Pending?
    // Whether the link calls the device when frames wait.
    private var listening = false

    // Frames read from the link, in `pool`, and the packets the driver gets of them, prepared by the offloads it had
    // and delivered in order as it gives buffers.
    private struct Pending {
        var resets: Int
        var lengths: [Int]
        var nextFrame = 0
        var offloads: UInt64 = 0
        var packets: [Packet] = []
        var nextPacket = 0

        var isDelivered: Bool { nextFrame == lengths.count && nextPacket == packets.count }

        // Leaves the frames from the next packet's on to be prepared again.
        mutating func restart() {
            nextFrame = packets[nextPacket].frame
            packets = []
            nextPacket = 0
        }
    }

    // A frame as it is, in `pool`, or one of its segments, in `segmentBuffer`.
    private struct Packet {
        var header: NetHeader
        var bytes: UnsafeRawBufferPointer
        var frame: Int
        var startsFrame: Bool
    }

    // `linkDownTime` is how long the link stays down when it moves to another network.
    init(
        memory: GuestMemory, macAddress: MACAddress, link: HypervisorEngine.NetworkLink,
        linkDownTime: DispatchTimeInterval = .seconds(2), powerManaged: Bool = false,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.macAddress = macAddress
        self.link = link
        self.linkDownTime = linkDownTime
        super.init(
            memory: memory, deviceType: 1, classCode: 0x02_0000, features: Self.features,
            queueSizes: [Self.queueSize, Self.queueSize, Self.queueSize], powerManaged: powerManaged,
            interruptLine: interruptLine, sendMessage: sendMessage)
    }

    deinit {
        for buffer in pool {
            buffer.deallocate()
        }
        segmentBuffer.deallocate()
    }

    // MARK: - Configuration (5.1.4)

    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        // The MAC address, then the status, with VIRTIO_NET_S_LINK_UP.
        Self.read(macAddress.bytes + [isLinkUp ? 1 : 0, 0], at: offset, width: width)
    }

    override func driverReady() {
        // A driver starts with the guest offloads it took (5.1.6.5.8.1).
        guestOffloads = negotiatedFeatures & Self.guestOffloadFeatures
        scheduleReceive()
        scheduleTransmit()
    }

    override func resetDeviceSpecific() {
        guestOffloads = 0
        receiveBuffers = []
    }

    // MARK: - Link

    // Moves the device to another link: down at once, up again after `linkDownTime`, so that the guest takes a new
    // address (ADR-0042). The previous link may be stopped once this returns.
    func replaceLink(_ link: HypervisorEngine.NetworkLink) {
        let change = deviceLock.withLock {
            self.link = link
            return takeLinkDown()
        }
        // The passes that took the previous link end before it stops. The new one has not been listened to.
        transmitQueue.sync {}
        receiveQueue.sync { listening = false }
        bringLinkUp(after: change)
    }

    // Down at once on a link that carries nothing, until `replaceLink` (ADR-0078, amended 2026-12-08). The previous
    // link may be stopped once this returns.
    func dropLink(for unlinked: HypervisorEngine.NetworkLink) {
        deviceLock.withLock {
            link = unlinked
            _ = takeLinkDown()
        }
        transmitQueue.sync {}
        receiveQueue.sync { listening = false }
    }

    // With `deviceLock` held.
    private func takeLinkDown() -> Int {
        isLinkUp = false
        linkChanges += 1
        announceConfigurationChange()
        return linkChanges
    }

    private func bringLinkUp(after change: Int) {
        receiveQueue.asyncAfter(deadline: .now() + linkDownTime) { [weak self] in
            guard let self else { return }
            let raised = deviceLock.withLock {
                guard linkChanges == change else { return false }
                isLinkUp = true
                announceConfigurationChange()
                return true
            }
            if raised { scheduleReceive() }
        }
    }

    // MARK: - Saved state (ADR-0064)

    // The guest's offloads and the receive buffers the device holds, by their heads. Frames read from the link and
    // not yet delivered are not kept: the network may drop them.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var macAddress: [UInt8]
        var guestOffloads: UInt64
        var receiveHeads: [UInt16]
    }

    // The passes under way end, and none takes buffers or frames until `resume`.
    func quiesce() {
        quiesceTransport()
        drain()
    }

    func resume() {
        let restored = deviceLock.withLock {
            defer { linkReturns = false }
            return linkReturns
        }
        resumeTransport()
        if restored {
            // A restored machine is on this run's link, which may be another network: the guest takes an address.
            bringLinkUp(after: deviceLock.withLock { takeLinkDown() })
        }
        scheduleReceive()
        scheduleTransmit()
    }

    func capture() -> DeviceState {
        deviceLock.withLock {
            .network(
                SavedState(
                    transport: capturedTransport(), macAddress: macAddress.bytes, guestOffloads: guestOffloads,
                    receiveHeads: receiveBuffers.map(\.head)))
        }
    }

    func restore(_ saved: DeviceState) throws {
        guard case .network(let saved) = saved else { throw DeviceState.mismatch("the virtio network device", saved) }
        let name = "the virtio network device"
        guard saved.macAddress == macAddress.bytes else {
            throw DeviceState.invalid(name, "had another MAC address")
        }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: name)
            // Not by the driver's features: a driver that cleared FEATURES_OK and wrote others keeps its offloads.
            guard saved.guestOffloads & ~Self.guestOffloadFeatures == 0,
                saved.receiveHeads.count <= Int(queues[Queue.receive].size)
            else { throw DeviceState.invalid(name, "has offloads or buffers its driver did not give") }
            do {
                receiveBuffers = try saved.receiveHeads.map {
                    try queues[Queue.receive].heldChain(from: $0, in: memory)
                }
            } catch {
                throw DeviceState.invalid(name, "holds a receive buffer its ring does not describe")
            }
            guestOffloads = saved.guestOffloads
            linkReturns = true
        }
    }

    // MARK: - Queues

    override func process(queue index: Int) {
        switch index {
        case Queue.receive: scheduleReceive()
        case Queue.transmit: scheduleTransmit()
        case Queue.control: control()
        default: break
        }
    }

    override func stop() {
        super.stop()
        drain()
    }

    // Waits for the passes scheduled so far.
    func drain() {
        transmitQueue.sync {}
        receiveQueue.sync {}
    }

    private func scheduleTransmit() {
        let already = scheduled.withLock { state in
            defer { state.transmit = true }
            return state.transmit
        }
        if !already { transmitQueue.async { [weak self] in self?.transmit() } }
    }

    private func scheduleReceive() {
        let already = scheduled.withLock { state in
            defer { state.receive = true }
            return state.receive
        }
        if !already { receiveQueue.async { [weak self] in self?.receive() } }
    }

    // MARK: - Control queue (5.1.6.5)

    // With `deviceLock` held. A pass that receives picks up a new offload at its next frame.
    private func control() {
        let chains: [Virtqueue.Chain]
        do {
            chains = try queues[Queue.control].takeAvailable(from: memory)
        } catch {
            needsReset()
            return
        }
        let acknowledged = chains.map { chain in
            let ack: [UInt8] = [command(Virtqueue.read(chain, from: memory, limit: 64)) ? 0 : 1]
            return (chain, ack.withUnsafeBytes { Virtqueue.write($0, into: chain, at: 0, of: memory) })
        }
        complete(acknowledged, on: Queue.control)
    }

    // Applies a command: VIRTIO_NET_CTRL_GUEST_OFFLOADS_SET within the driver's guest offloads, nothing else.
    private func command(_ request: Data) -> Bool {
        guard negotiatedFeatures & Feature.controlGuestOffloads != 0, request.count >= 10,
            request[request.startIndex] == 5,
            request[request.startIndex + 1] == 0
        else { return false }
        let offloads = request.le(UInt64.self, at: 2)
        guard offloads & ~(negotiatedFeatures & Self.guestOffloadFeatures) == 0 else { return false }
        guestOffloads = offloads
        return true
    }

    // MARK: - Sending (5.1.6.2)

    private func transmit() {
        var arena: UnsafeMutableRawBufferPointer?
        defer { arena?.deallocate() }
        var frames: [Range<Int>] = []
        let taken = deviceLock.withLock { () -> (link: HypervisorEngine.NetworkLink, features: UInt64)? in
            scheduled.withLock { $0.transmit = false }
            guard isDriverReady, !isQuiesced else { return nil }
            let chains: [Virtqueue.Chain]
            do {
                chains = try queues[Queue.transmit].takeAvailable(from: memory)
            } catch {
                needsReset()
                return nil
            }
            // The driver may change its buffers after handing them over: only the copy is read.
            let lengths = chains.map { chain in
                let length = chain.readableLength
                return (NetHeader.length...NetHeader.length + Self.largestFrame).contains(length) ? length : 0
            }
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(lengths.reduce(0, +), 1), alignment: 16)
            arena = buffer
            var offset = 0
            for (chain, length) in zip(chains, lengths) where length > 0 {
                let copied = Virtqueue.copy(
                    chain, from: memory, into: UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<offset + length])
                )
                frames.append(offset..<offset + copied)
                offset += copied
            }
            complete(chains.map { ($0, 0) }, on: Queue.transmit)
            return isLinkUp ? (link, negotiatedFeatures) : nil
        }
        guard let taken, let arena else { return }

        var plans: [(frame: UnsafeMutableRawBufferPointer, plan: TransmitPlan)] = []
        for range in frames where range.count >= NetHeader.length {
            let header = NetHeader(
                UnsafeRawBufferPointer(rebasing: arena[range.lowerBound..<range.lowerBound + NetHeader.length]))
            let frame = UnsafeMutableRawBufferPointer(
                rebasing: arena[range.lowerBound + NetHeader.length..<range.upperBound])
            plans.append((frame, Self.plan(transmitting: frame, header: header, features: taken.features)))
        }
        let segmentBytes = plans.reduce(0) { total, entry in
            guard case .segment(let segments) = entry.plan else { return total }
            return total + segments.count * segments.segmentLength
        }
        let segmentArena = UnsafeMutableRawBufferPointer.allocate(byteCount: max(segmentBytes, 1), alignment: 16)
        defer { segmentArena.deallocate() }
        var offset = 0
        var outputs: [UnsafeRawBufferPointer] = []
        for (frame, plan) in plans {
            switch plan {
            case .drop:
                continue
            case .send:
                outputs.append(UnsafeRawBufferPointer(frame))
            case .segment(let segments):
                for index in 0..<segments.count {
                    let room = UnsafeMutableRawBufferPointer(
                        rebasing: segmentArena[offset..<offset + segments.segmentLength])
                    let length = segments.write(index, into: room)
                    outputs.append(UnsafeRawBufferPointer(rebasing: room[0..<length]))
                    offset += length
                }
            }
        }
        if !outputs.isEmpty { taken.link.write(outputs) }
    }

    enum TransmitPlan {
        case drop
        case send
        case segment(TCPSegments)
    }

    // What becomes of a frame the driver sends: dropped unless its header asks only for what the driver took, sent
    // as it is, with a partial checksum completed in place, or cut into segments no larger than the MTU, since a frame
    // written to the link carries no segment size.
    static func plan(transmitting frame: UnsafeMutableRawBufferPointer, header: NetHeader, features: UInt64)
        -> TransmitPlan
    {
        let bytes = UnsafeRawBufferPointer(frame)
        guard let network = FrameHeaders.network(of: bytes) else { return .drop }
        let needsChecksum = header.flags & NetHeader.needsChecksum != 0
        if needsChecksum {
            let end = Int(header.checksumStart) + Int(header.checksumOffset) + 2
            guard features & Feature.checksum != 0, end <= frame.count else { return .drop }
        }
        switch header.gsoType {
        case NetHeader.GSO.none:
            guard frame.count - network <= mtu else { return .drop }
            if needsChecksum {
                InternetChecksum.complete(frame, start: Int(header.checksumStart), offset: Int(header.checksumOffset))
            }
            return .send
        case NetHeader.GSO.tcpv4, NetHeader.GSO.tcpv6:
            let isIPv6 = header.gsoType == NetHeader.GSO.tcpv6
            guard needsChecksum, features & (isIPv6 ? Feature.hostTSO6 : Feature.hostTSO4) != 0,
                frame.count <= largestFrame, let headers = FrameHeaders(bytes), headers.isIPv6 == isIPv6,
                case .tcp(let tcpHeaderLength) = headers.transport,
                headers.ipHeaderLength + tcpHeaderLength + Int(header.segmentSize) <= mtu,
                let segments = TCPSegments(bytes, headers: headers, segmentSize: Int(header.segmentSize)),
                segments.count <= segmentLimit
            else { return .drop }
            return .segment(segments)
        default:
            // UDP, ECN and anything else the device did not offer.
            return .drop
        }
    }

    // MARK: - Receiving (5.1.6.3, 5.1.6.4)

    private func receive() {
        while true {
            let (link, room) = deviceLock.withLock { () -> (HypervisorEngine.NetworkLink, Room?) in
                scheduled.withLock { $0.receive = false }
                guard isDriverReady, isLinkUp, !isQuiesced, takeReceiveBuffers() else { return (link, nil) }
                return (link, Room(resets: resets, buffers: receiveBuffers.count, offloads: guestOffloads))
            }
            // Frames read before a reset go, as do those a device that cannot deliver holds.
            if pending?.resets != room?.resets { pending = nil }
            guard let room, room.buffers > 0 else {
                // The driver's buffers, DRIVER_OK and the link coming up each schedule this again.
                listen(to: link, false)
                return
            }
            var next: Pending
            if let pending {
                next = pending
            } else {
                preparePool(frameSize: link.maximumFrameSize)
                let buffers = Array(pool.prefix(min(room.buffers, Self.receiveBatch)))
                var lengths = link.read(buffers)
                if lengths.isEmpty {
                    // A frame that came before the link listened is read here.
                    listen(to: link, true)
                    lengths = link.read(buffers)
                    guard !lengths.isEmpty else { return }
                }
                listen(to: link, false)
                next = Pending(resets: room.resets, lengths: lengths)
            }
            if next.nextPacket == next.packets.count {
                next = prepare(next, offloads: room.offloads, buffers: room.buffers)
            }
            pending = next
            let delivery = unlessReset(since: next.resets) { () -> Delivery in
                _ = takeReceiveBuffers()
                var used: [(chain: Virtqueue.Chain, written: Int)] = []
                let delivery = deliverPending(into: &used)
                complete(used, on: Queue.receive)
                return delivery
            }
            switch delivery {
            case .waiting?:
                // The rest waits for the driver's buffers, whose notification schedules this again.
                return
            case .offloadsChanged?:
                pending?.restart()
            case .delivered?:
                if pending?.isDelivered ?? true { pending = nil }
            case nil:
                pending = nil
            }
        }
    }

    // What a pass can deliver: the buffers the driver gave, and the offloads it has.
    private struct Room {
        var resets: Int
        var buffers: Int
        var offloads: UInt64
    }

    private enum Delivery {
        case delivered
        case waiting
        case offloadsChanged
    }

    // Has the link call the device only while it waits for frames, with buffers and no frames held: vmnet calls again
    // and again while frames wait unread.
    private func listen(to link: HypervisorEngine.NetworkLink, _ listens: Bool) {
        guard listens != listening else { return }
        listening = listens
        guard listens else {
            link.onReadable(nil)
            return
        }
        link.onReadable { [weak self] in self?.scheduleReceive() }
    }

    // Takes the buffers the driver made available into `receiveBuffers`, with `deviceLock` held; false after a
    // malformed chain.
    private func takeReceiveBuffers() -> Bool {
        do {
            receiveBuffers += try queues[Queue.receive].takeAvailable(from: memory)
            return true
        } catch {
            needsReset()
            return false
        }
    }

    private func preparePool(frameSize: Int) {
        guard pool.first.map({ $0.count < frameSize }) ?? true else { return }
        for buffer in pool {
            buffer.deallocate()
        }
        pool = (0..<Self.receiveBatch).map { _ in
            UnsafeMutableRawBufferPointer.allocate(byteCount: max(frameSize, 1), alignment: 16)
        }
    }

    // The packets of the frames that come next, until there are as many as `buffers` or no frames are left, without
    // `deviceLock`: the device cuts frames here, in host memory, and only copies them into guest memory with the lock
    // held. `segmentBuffer` is reused, so this follows the delivery of every packet before.
    private func prepare(_ pending: Pending, offloads: UInt64, buffers: Int) -> Pending {
        var pending = pending
        var plans: [(frame: Int, plan: ReceivePlan)] = []
        var count = 0
        var bytes = 0
        while pending.nextFrame < pending.lengths.count, count < buffers {
            let frame = pending.nextFrame
            let plan = Self.plan(
                receiving: UnsafeMutableRawBufferPointer(rebasing: pool[frame][0..<pending.lengths[frame]]),
                offloads: offloads)
            switch plan {
            case .drop:
                break
            case .whole:
                count += 1
            case .segment(let segments):
                count += segments.count
                bytes += segments.count * segments.segmentLength
            }
            plans.append((frame, plan))
            pending.nextFrame += 1
        }
        if segmentBuffer.count < bytes {
            segmentBuffer.deallocate()
            segmentBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes, alignment: 16)
        }
        let segmentHeader = NetHeader(flags: offloads & Feature.guestChecksum != 0 ? NetHeader.dataValid : 0)
        var offset = 0
        pending.packets = []
        for (frame, plan) in plans {
            switch plan {
            case .drop:
                continue
            case .whole(let header):
                let bytes = UnsafeRawBufferPointer(rebasing: pool[frame][0..<pending.lengths[frame]])
                pending.packets.append(Packet(header: header, bytes: bytes, frame: frame, startsFrame: true))
            case .segment(let segments):
                for index in 0..<segments.count {
                    let room = UnsafeMutableRawBufferPointer(
                        rebasing: segmentBuffer[offset..<offset + segments.segmentLength])
                    let length = segments.write(index, into: room)
                    pending.packets.append(
                        Packet(
                            header: segmentHeader, bytes: UnsafeRawBufferPointer(rebasing: room[0..<length]),
                            frame: frame, startsFrame: index == 0))
                    offset += length
                }
            }
        }
        pending.offloads = offloads
        pending.nextPacket = 0
        return pending
    }

    // Delivers the prepared packets as far as the buffers go, with `deviceLock` held. A frame waits for another
    // preparation if the driver changed its offloads before its first packet.
    private func deliverPending(into used: inout [(chain: Virtqueue.Chain, written: Int)]) -> Delivery {
        guard var state = pending else { return .delivered }
        defer { pending = state }
        while state.nextPacket < state.packets.count {
            let packet = state.packets[state.nextPacket]
            if packet.startsFrame, guestOffloads != state.offloads { return .offloadsChanged }
            guard place(packet.header, packet.bytes, into: &used) else { return .waiting }
            state.nextPacket += 1
        }
        return .delivered
    }

    // Writes a header and its frame into the buffers at the front of `receiveBuffers`: one, or with
    // VIRTIO_NET_F_MRG_RXBUF as many as it takes, all but the last full (5.1.6.4.1). False when there are too few
    // yet; a frame that the first buffer can never hold without mergeable buffers is dropped.
    private func place(
        _ header: NetHeader, _ frame: UnsafeRawBufferPointer, into used: inout [(chain: Virtqueue.Chain, written: Int)]
    ) -> Bool {
        let total = NetHeader.length + frame.count
        let mergeable = negotiatedFeatures & Feature.mergeableBuffers != 0
        var count = 0
        var room = 0
        while room < total {
            guard count < receiveBuffers.count, mergeable || count == 0 else { break }
            room += receiveBuffers[count].writableLength
            count += 1
        }
        guard room >= total else {
            // A buffer that is too small stays for a smaller frame.
            return !mergeable && !receiveBuffers.isEmpty
        }
        var header = header
        header.bufferCount = UInt16(count)
        var parts = receiveBuffers.prefix(count).map { (chain: $0, written: 0) }
        receiveBuffers.removeFirst(count)
        var part = 0
        func put(_ bytes: UnsafeRawBufferPointer) {
            var done = 0
            while done < bytes.count {
                let space = parts[part].chain.writableLength - parts[part].written
                guard space > 0 else {
                    part += 1
                    continue
                }
                let length = min(space, bytes.count - done)
                Virtqueue.write(
                    UnsafeRawBufferPointer(rebasing: bytes[done..<done + length]), into: parts[part].chain,
                    at: parts[part].written, of: memory)
                parts[part].written += length
                done += length
            }
        }
        withUnsafeTemporaryAllocation(byteCount: NetHeader.length, alignment: 2) { bytes in
            header.write(into: bytes)
            put(UnsafeRawBufferPointer(bytes))
        }
        put(frame)
        used += parts
        return true
    }

    enum ReceivePlan {
        case drop
        case whole(NetHeader)
        case segment(TCPSegments)
    }

    // What the driver gets of a frame from the link, by the offloads it has now. A TCP frame that vmnet coalesced goes
    // whole to a driver that takes TSO for its IP version, without CWR as GUEST_ECN is not offered, with the
    // pseudo-header's sum in its checksum; otherwise it goes in segments of the MTU. vmnet verified the checksums of
    // what it gives (vmnet_enable_checksum_offload_key), so TCP and UDP are DATA_VALID with GUEST_CSUM.
    static func plan(receiving frame: UnsafeMutableRawBufferPointer, offloads: UInt64) -> ReceivePlan {
        let bytes = UnsafeRawBufferPointer(frame)
        let headers = FrameHeaders(bytes)
        let checksummed = offloads & Feature.guestChecksum != 0
        guard let network = FrameHeaders.network(of: bytes) else { return .drop }
        guard frame.count - network > mtu else {
            let verified = headers.map { $0.transport != .other } ?? false
            return .whole(NetHeader(flags: checksummed && verified ? NetHeader.dataValid : 0))
        }
        guard let headers, case .tcp(let tcpHeaderLength) = headers.transport,
            let segments = TCPSegments(
                bytes, headers: headers, segmentSize: mtu - headers.ipHeaderLength - tcpHeaderLength),
            frame.count <= largestFrame
        else { return .drop }
        let tcp = headers.transportOffset
        let congestion = frame[tcp + 13] & 0x80 != 0
        guard checksummed, !congestion, offloads & (headers.isIPv6 ? Feature.guestTSO6 : Feature.guestTSO4) != 0
        else { return .segment(segments) }
        let length = frame.count - tcp
        frame.storeBE16(
            InternetChecksum.fold(headers.pseudoHeaderSum(of: bytes, protocol: 6, length: length)), at: tcp + 16)
        return .whole(
            NetHeader(
                flags: NetHeader.needsChecksum, gsoType: headers.isIPv6 ? NetHeader.GSO.tcpv6 : NetHeader.GSO.tcpv4,
                headerLength: UInt16(segments.headerLength), segmentSize: UInt16(segments.segmentSize),
                checksumStart: UInt16(tcp), checksumOffset: 16))
    }
}

// struct virtio_net_hdr (5.1.6), little-endian, as VIRTIO_F_VERSION_1 has it: with `num_buffers`.
struct NetHeader: Equatable {
    static let length = 12
    static let needsChecksum: UInt8 = 1
    static let dataValid: UInt8 = 2

    enum GSO {
        static let none: UInt8 = 0
        static let tcpv4: UInt8 = 1
        static let tcpv6: UInt8 = 4
    }

    var flags: UInt8 = 0
    var gsoType: UInt8 = 0
    var headerLength: UInt16 = 0
    var segmentSize: UInt16 = 0
    var checksumStart: UInt16 = 0
    var checksumOffset: UInt16 = 0
    var bufferCount: UInt16 = 0

    init(
        flags: UInt8 = 0, gsoType: UInt8 = 0, headerLength: UInt16 = 0, segmentSize: UInt16 = 0,
        checksumStart: UInt16 = 0, checksumOffset: UInt16 = 0, bufferCount: UInt16 = 0
    ) {
        self.flags = flags
        self.gsoType = gsoType
        self.headerLength = headerLength
        self.segmentSize = segmentSize
        self.checksumStart = checksumStart
        self.checksumOffset = checksumOffset
        self.bufferCount = bufferCount
    }

    init(_ bytes: UnsafeRawBufferPointer) {
        func word(_ offset: Int) -> UInt16 {
            UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
        flags = bytes[0]
        gsoType = bytes[1]
        headerLength = word(2)
        segmentSize = word(4)
        checksumStart = word(6)
        checksumOffset = word(8)
        bufferCount = word(10)
    }

    // Into the first `length` bytes of `bytes`.
    func write(into bytes: UnsafeMutableRawBufferPointer) {
        bytes[0] = flags
        bytes[1] = gsoType
        bytes.storeBytes(of: headerLength.littleEndian, toByteOffset: 2, as: UInt16.self)
        bytes.storeBytes(of: segmentSize.littleEndian, toByteOffset: 4, as: UInt16.self)
        bytes.storeBytes(of: checksumStart.littleEndian, toByteOffset: 6, as: UInt16.self)
        bytes.storeBytes(of: checksumOffset.littleEndian, toByteOffset: 8, as: UInt16.self)
        bytes.storeBytes(of: bufferCount.littleEndian, toByteOffset: 10, as: UInt16.self)
    }
}
