import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The network device as NetKVM and Linux's virtio_net drive it, on a link the test plays the network for (VIRTIO 1.3,
// 5.1, ADR-0042).
@Suite(.timeLimit(.minutes(1))) struct VirtioNetTests {
    static let mac = MACAddress(bytes: TestFrames.guest)
    // What NetKVM takes by default: no mergeable buffers, receive segment coalescing on.
    static let netkvm =
        VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors | VirtioPCIFunction.eventIndex
        | VirtioNet.Feature.mac | VirtioNet.Feature.status | VirtioNet.Feature.checksum
        | VirtioNet.Feature.guestChecksum
        | VirtioNet.Feature.hostTSO4 | VirtioNet.Feature.hostTSO6 | VirtioNet.Feature.guestTSO4
        | VirtioNet.Feature.guestTSO6 | VirtioNet.Feature.controlQueue | VirtioNet.Feature.controlGuestOffloads
    // What Linux takes: everything offered.
    static let linux =
        VirtioNet.features | VirtioPCIFunction.indirectDescriptors | VirtioPCIFunction.eventIndex
        | VirtioPCIFunction.version1

    // The network, which keeps what the device writes and has frames waiting for it to read.
    final class FakeLink: Sendable {
        struct State {
            var waiting: [[UInt8]] = []
            var writes: [[[UInt8]]] = []
            var reads = 0
            var readQoS: [DispatchQoS.QoSClass?] = []
            var readable: (@Sendable () -> Void)?
            var blocksNextRead = false
        }

        let state = Mutex(State())
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)

        var link: HypervisorEngine.NetworkLink {
            HypervisorEngine.NetworkLink(
                maximumFrameSize: 65550,
                write: { frames in self.state.withLock { $0.writes.append(frames.map { [UInt8]($0) }) } },
                read: { buffers in self.read(into: buffers) },
                onReadable: { handler in self.state.withLock { $0.readable = handler } }, stop: {})
        }

        private func read(into buffers: [UnsafeMutableRawBufferPointer]) -> [Int] {
            let blocks = state.withLock { state in
                defer { state.blocksNextRead = false }
                return state.blocksNextRead
            }
            if blocks {
                entered.signal()
                _ = gate.wait(timeout: .now() + 10)
            }
            return state.withLock { state in
                state.reads += 1
                state.readQoS.append(DispatchQoS.QoSClass(rawValue: qos_class_self()))
                let frames = state.waiting.prefix(buffers.count)
                state.waiting.removeFirst(frames.count)
                return zip(frames, buffers).map { frame, buffer in
                    buffer.copyBytes(from: frame)
                    return frame.count
                }
            }
        }

        var frames: [[UInt8]] { state.withLock { $0.writes.flatMap(\.self) } }
        var isListened: Bool { state.withLock { $0.readable != nil } }

        // Frames from the network; the link tells the device.
        func arrive(_ frames: [[UInt8]]) {
            let handler = state.withLock { state in
                state.waiting += frames
                return state.readable
            }
            handler?()
        }
    }

    let driver = VirtioDriver()
    let network = FakeLink()
    let device: VirtioNet

    init() throws {
        let sender = driver.interruptSender
        device = VirtioNet(
            memory: driver.memory, macAddress: try #require(Self.mac), link: network.link,
            linkDownTime: .seconds(1), interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(device)
    }

    func start(_ features: UInt64, vectors: Bool = false) {
        driver.start(features: features, queueSizes: [256, 256, 16], vectors: vectors)
        device.drain()
    }

    // Sends frames, each with its header in a buffer of its own, and returns what the link got.
    func send(_ frames: [(header: [UInt8], frame: [UInt8])], indirect: Bool = false) -> [[UInt8]] {
        let before = network.frames.count
        for (header, frame) in frames {
            driver.post(on: 1, readable: [driver.buffer(header), driver.buffer(frame)], indirect: indirect)
        }
        driver.notify(1)
        device.drain()
        #expect(driver.used(on: 1).map(\.written) == [Int](repeating: 0, count: frames.count))
        return Array(network.frames.dropFirst(before))
    }

    // NetKVM: header and parsed headers, then two pieces, indirect. Linux: header and linear part, then a fragment.
    func send(_ header: [UInt8], _ frame: [UInt8], headers: Int, linux: Bool) -> [[UInt8]] {
        let bytes = header + frame
        let cuts = [0] + (linux ? [12 + 128] : [12 + headers, 12 + headers + 1001]) + [bytes.count]
        let buffers = zip(cuts, cuts.dropFirst()).map { driver.buffer(Array(bytes[$0..<$1])) }
        let before = network.frames.count
        driver.post(on: 1, readable: buffers, indirect: !linux)
        driver.notify(1)
        device.drain()
        #expect(driver.used(on: 1).map(\.written) == [0])
        return Array(network.frames.dropFirst(before))
    }

    // Receive buffers of `length` bytes, in one descriptor, or as NetKVM makes them: in pages of an indirect table.
    @discardableResult
    func post(_ count: Int, buffersOf length: Int, inPages: Bool = false) -> [[VirtioDriver.Buffer]] {
        let buffers = (0..<count).map { _ in
            guard inPages else { return [driver.room(length)] }
            let pages = (length - 12) / 4096
            return [driver.room(12)] + (0..<pages).map { _ in driver.room(4096) }
                + [driver.room(length - 12 - pages * 4096)]
        }
        for buffer in buffers {
            driver.post(on: 0, writable: buffer, indirect: inPages)
        }
        driver.notify(0)
        device.drain()
        return buffers
    }

    // What the device wrote into each receive buffer it returned since the last call.
    func received() -> [[UInt8]] {
        driver.used(on: 0).map { entry in
            Array(driver.buffers(ofChain: entry.head, on: 0).flatMap { driver.read($0) }.prefix(entry.written))
        }
    }

    func receive(_ frames: [[UInt8]]) {
        network.arrive(frames)
        device.drain()
    }

    // VIRTIO_NET_CTRL_GUEST_OFFLOADS_SET with `offloads`.
    static func offloadsCommand(_ offloads: UInt64) -> [UInt8] {
        [5, 0] + (0..<8).map { UInt8(truncatingIfNeeded: offloads >> (8 * UInt64($0))) }
    }

    // Sends a command on the control queue and returns its answer.
    func command(_ bytes: [UInt8]) -> UInt8? {
        let ack = driver.room(1)
        driver.post(on: 2, readable: [driver.buffer(bytes)], writable: [ack])
        driver.notify(2)
        guard driver.used(on: 2).first?.written == 1 else { return nil }
        return driver.read(ack).first
    }

    // Frames whose payload is `segments` segments of 1448 bytes, behind TCP headers with a timestamp, as vmnet
    // coalesces them.
    static func coalesced(segments: Int = 40, ipv6: Bool = false, flags: UInt8 = 0x18) -> [UInt8] {
        TestFrames.tcp(
            TestFrames.TCP(
                sequence: 5000, flags: flags, options: TestFrames.timestamp,
                payload: TestFrames.payload(segments * 1448)), ipv6: ipv6)
    }

    // MARK: - Device

    @Test func offersItsFeaturesAddressAndLink() {
        let bits = [0, 1, 2, 5, 7, 8, 11, 12, 15, 16, 17, 28, 29, 32]
        #expect(driver.offeredFeatures == bits.reduce(0) { $0 | 1 << UInt64($1) })
        #expect(device.readConfiguration(at: 0x00, width: 4) == 0x1041_1AF4, "virtio, device type 1")
        #expect(device.readConfiguration(at: 0x08, width: 4) == 0x0200_0001, "an Ethernet controller")
        #expect((0..<6).map { UInt8(driver.configuration(UInt64($0), width: 1)) } == TestFrames.guest)
        #expect(driver.configuration(6, width: 2) == 1, "VIRTIO_NET_S_LINK_UP")
        #expect(driver.configuration(0, width: 4) == 0x00A7_0502)
        #expect(driver.common(0x12, width: 2) == 3, "receive, transmit and control queues")
    }

    // MARK: - Sending

    @Test func sendsTheFramesOfOneNotificationInOneWrite() {
        start(Self.linux)
        let frames = [60, 200, 1514].map { length in
            TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(length - 54)))
        }
        _ = send(frames.map { (TestFrames.header(), $0) })
        #expect(network.state.withLock { $0.writes } == [frames])
        // In an indirect table too.
        #expect(send([(TestFrames.header(), frames[1])], indirect: true) == [frames[1]])
    }

    @Test(arguments: [(false, false, 536), (false, false, 1448), (true, false, 1428), (false, true, 1448)])
    func cutsLargeSendsAtTheDriversSegmentSize(ipv6: Bool, tagged: Bool, segmentSize: Int) {
        start(Self.linux)
        let payload = TestFrames.payload(5000)
        let frame = TestFrames.tcp(
            TestFrames.TCP(
                sequence: 1000, flags: 0x80 | 0x10 | 0x08 | 0x01, options: TestFrames.timestamp, payload: payload),
            ipv6: ipv6, tagged: tagged, checksum: false)
        let network = tagged ? 18 : 14
        let transport = network + (ipv6 ? 40 : 20)
        let header = TestFrames.header(
            flags: 1, gso: ipv6 ? 4 : 1, headerLength: UInt16(transport + 32), segmentSize: UInt16(segmentSize),
            start: UInt16(transport), offset: 16)
        let segments = send([(header, frame)])
        let count = (payload.count + segmentSize - 1) / segmentSize
        #expect(segments.count == count)
        var carried: [UInt8] = []
        for (index, segment) in segments.enumerated() {
            #expect(TestFrames.checksumsHold(segment), "segment \(index)")
            #expect(segment.count - network <= 1500)
            let length = segment.count - transport - 32
            #expect(length == min(segmentSize, payload.count - index * segmentSize))
            if ipv6 {
                #expect(TestFrames.read16(segment, network + 4) == UInt16(32 + length))
            } else {
                #expect(TestFrames.read16(segment, network + 2) == UInt16(20 + 32 + length))
                #expect(TestFrames.read16(segment, network + 4) == 0x1234 &+ UInt16(index), "the identification")
            }
            #expect(TestFrames.read32(segment, transport + 4) == 1000 + UInt32(index * segmentSize))
            let flags = segment[transport + 13]
            #expect((flags & 0x80 != 0) == (index == 0), "CWR on the first only")
            #expect(flags & 0x09 == (index == count - 1 ? 0x09 : 0), "FIN and PSH on the last only")
            #expect(flags & 0x10 != 0, "ACK on every one")
            carried += segment[(transport + 32)...]
        }
        #expect(carried == payload)
    }

    @Test func completesPartialChecksums() {
        start(Self.linux)
        let tcp = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(301)), checksum: false)
        let tcp6 = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(300)), ipv6: true, checksum: false)
        let udp = TestFrames.udp(TestFrames.payload(101), checksum: false)
        let sent = send([
            (TestFrames.header(flags: 1, start: 34, offset: 16), tcp),
            (TestFrames.header(flags: 1, start: 54, offset: 16), tcp6),
            (TestFrames.header(flags: 1, start: 34, offset: 6), udp),
        ])
        #expect(sent.count == 3)
        #expect(sent.allSatisfy(TestFrames.checksumsHold))
        // A fragment's checksum covers what the fragment has of the datagram, from csum_start on.
        let fragment = TestFrames.udpFragment(TestFrames.payload(400), datagramLength: 2008)
        let completed = send([(TestFrames.header(flags: 1, start: 34, offset: 6), fragment)])
        #expect(completed.count == 1)
        let pseudo = TestFrames.sum([10, 0, 2, 2, 10, 0, 2, 15]) + 17 + 2008
        let field = TestFrames.read16(completed.first ?? [], 40)
        var check = completed.first ?? []
        check.replaceSubrange(40..<42, with: TestFrames.be16(TestFrames.fold(pseudo)))
        #expect(field == ~TestFrames.fold(TestFrames.sum(Array(check[34...]))))
    }

    // NetKVM and Linux offloads must preserve complete frames on the link (ADR-0042).
    @Test(arguments: [false, true])
    func sendsFullFramesWhole(linux: Bool) {
        start(linux ? Self.linux : Self.netkvm)
        let options = linux ? TestFrames.timestamp : []
        func full(ipv6: Bool = false, tagged: Bool = false, checksum: Bool = true) -> [UInt8] {
            let payload = TestFrames.payload(1500 - (ipv6 ? 40 : 20) - 20 - options.count)
            return TestFrames.tcp(
                TestFrames.TCP(options: options, payload: payload), ipv6: ipv6, tagged: tagged, checksum: checksum)
        }
        let headers = 14 + 20 + 20 + options.count
        let partial = { (start: UInt16) in TestFrames.header(flags: 1, start: start, offset: 16) }
        #expect(send(TestFrames.header(), full(), headers: headers, linux: linux) == [full()])
        #expect(send(partial(34), full(checksum: false), headers: headers, linux: linux) == [full()])
        #expect(
            send(partial(38), full(tagged: true, checksum: false), headers: headers + 4, linux: linux)
                == [full(tagged: true)])
        #expect(
            send(partial(54), full(ipv6: true, checksum: false), headers: headers + 20, linux: linux)
                == [full(ipv6: true)])
        for ipv6 in [false, true] {
            let transport = 14 + (ipv6 ? 40 : 20)
            let size = 1514 - transport - 20 - options.count
            let payload = TestFrames.payload(size + 124)
            let large = TestFrames.tcp(
                TestFrames.TCP(flags: 0x18, options: options, payload: payload), ipv6: ipv6, checksum: false)
            let header = TestFrames.header(
                flags: 1, gso: ipv6 ? 4 : 1, headerLength: UInt16(transport + 20 + options.count),
                segmentSize: UInt16(size), start: UInt16(transport), offset: 16)
            let segments = send(header, large, headers: transport + 20 + options.count, linux: linux)
            #expect(segments.first == full(ipv6: ipv6))
            #expect(segments.count == 2 && segments.allSatisfy(TestFrames.checksumsHold))
            #expect(segments.flatMap { $0[(transport + 20 + options.count)...] } == payload)
        }
    }

    @Test func dropsFramesTheDriverDescribedWrongly() throws {
        let tcp = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(5000)), checksum: false)
        let gso = NetHeader(
            flags: 1, gsoType: 1, headerLength: 54, segmentSize: 1460, checksumStart: 34, checksumOffset: 16)
        var ecn = gso
        ecn.gsoType = 0x81
        var noSize = gso
        noSize.segmentSize = 0
        var tooBig = gso
        tooBig.segmentSize = 1461
        var tiny = gso
        tiny.segmentSize = 50
        var asIPv6 = gso
        asIPv6.gsoType = 4
        let tcp6 = NetHeader(
            flags: 1, gsoType: 4, headerLength: 74, segmentSize: 1440, checksumStart: 54, checksumOffset: 16)
        var udpSegmentation = gso
        udpSegmentation.gsoType = 3
        var withoutChecksum = gso
        withoutChecksum.flags = 0
        let partial = NetHeader(flags: 1, checksumStart: 34, checksumOffset: 16)
        var pastTheEnd = partial
        pastTheEnd.checksumStart = 990
        var longIP = tcp
        longIP.replaceSubrange(16..<18, with: TestFrames.be16(TestFrames.read16(tcp, 16) + 1))
        var extensionHeader = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(5000)), ipv6: true)
        extensionHeader[14 + 6] = 0
        // IPv6 lets a packet's length agree with a frame of more than 65554 bytes.
        let overLargest = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(65515)), ipv6: true)
        let all = Self.linux
        let cases: [(String, [UInt8], NetHeader, UInt64)] = [
            ("segmentation the driver did not take", tcp, gso, all & ~VirtioNet.Feature.hostTSO4),
            ("the ECN bit", tcp, ecn, all),
            (
                "NEEDS_CSUM without VIRTIO_NET_F_CSUM", Array(tcp.prefix(1000)), partial,
                all & ~VirtioNet.Feature.checksum
            ),
            ("a checksum past the end", Array(tcp.prefix(1000)), pastTheEnd, all),
            ("segmentation without NEEDS_CSUM", tcp, withoutChecksum, all),
            ("a segment size of 0", tcp, noSize, all),
            ("segments larger than the MTU", tcp, tooBig, all),
            ("more than 1024 segments", TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(60000))), tiny, all),
            ("TCPv6 segmentation of IPv4", tcp, asIPv6, all),
            ("UDP segmentation", TestFrames.udp(TestFrames.payload(5000)), udpSegmentation, all),
            ("TCP segmentation of UDP", TestFrames.udp(TestFrames.payload(5000)), gso, all),
            ("an IPv6 extension header", extensionHeader, tcp6, all),
            ("an IP length that disagrees", longIP, gso, all),
            ("a frame over 64 KiB", overLargest, tcp6, all),
            (
                "a frame over the MTU", TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(1461))), NetHeader(),
                all
            ),
            ("no Ethernet header", [UInt8](repeating: 0, count: 10), NetHeader(), all),
        ]
        for (name, frame, header, features) in cases {
            var bytes = frame
            let plan = bytes.withUnsafeMutableBytes {
                VirtioNet.plan(transmitting: $0, header: header, features: features)
            }
            guard case .drop = plan else {
                Issue.record("\(name) was not dropped")
                continue
            }
        }
        // The chain of a dropped frame comes back, and the frames beside it go.
        start(Self.linux)
        let good = TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(100)))
        let sent = send([
            (TestFrames.header(flags: 1, gso: 0x81, segmentSize: 1460, start: 34, offset: 16), tcp),
            (TestFrames.header(), good),
        ])
        #expect(sent == [good])
    }

    // MARK: - Receiving

    // NetKVM's default: no mergeable buffers, 64 KiB receive buffers in indirect tables. A frame vmnet coalesced goes
    // whole, for the driver's segment coalescing.
    @Test(arguments: [false, true])
    func deliversCoalescedFramesWholeToADriverWithTSO(ipv6: Bool) throws {
        start(Self.netkvm)
        post(2, buffersOf: 65574, inPages: true)
        let frame = Self.coalesced(ipv6: ipv6)
        receive([frame])
        let delivered = try #require(received().first)
        #expect(delivered.count == 12 + frame.count)
        let network = 14
        let transport = network + (ipv6 ? 40 : 20)
        let header = delivered.withUnsafeBytes { NetHeader(UnsafeRawBufferPointer(rebasing: $0[0..<12])) }
        #expect(
            header
                == NetHeader(
                    flags: 1, gsoType: ipv6 ? 4 : 1, headerLength: UInt16(transport + 32),
                    segmentSize: UInt16(1500 - (ipv6 ? 40 : 20) - 32), checksumStart: UInt16(transport),
                    checksumOffset: 16, bufferCount: 1))
        // The pseudo-header's sum in the checksum field, as for a frame the driver sends with NEEDS_CSUM.
        let addresses = ipv6 ? Array(frame[22..<54]) : Array(frame[26..<34])
        let pseudo = TestFrames.sum(addresses) + 6 + UInt32(frame.count - transport)
        var expected = frame
        expected.replaceSubrange(transport + 16..<transport + 18, with: TestFrames.be16(TestFrames.fold(pseudo)))
        #expect(Array(delivered[12...]) == expected)
    }

    // Linux's: mergeable buffers of a page, which a coalesced frame fills one after the other.
    @Test func spreadsAFrameOverMergeableBuffers() throws {
        start(Self.linux)
        post(20, buffersOf: 4096)
        let frame = Self.coalesced()
        receive([frame])
        let parts = received()
        let count = (12 + frame.count + 4095) / 4096
        #expect(parts.count == count)
        #expect(parts.dropLast().allSatisfy { $0.count == 4096 }, "all but the last full")
        #expect(parts.last?.count == 12 + frame.count - (count - 1) * 4096)
        let bytes = parts.flatMap(\.self)
        let header = bytes.withUnsafeBytes { NetHeader(UnsafeRawBufferPointer(rebasing: $0[0..<12])) }
        #expect(header.bufferCount == UInt16(count) && header.gsoType == 1 && header.flags == 1)
        #expect(Array(bytes.dropFirst(12 + 54)) == Array(frame.dropFirst(54)), "past the checksum")
    }

    // A driver without TSO for the frame, or a frame with CWR, which a driver without GUEST_ECN may not get whole,
    // gets the frame in segments of the MTU with complete checksums, DATA_VALID only with GUEST_CSUM.
    @Test(arguments: [
        (VirtioNetTests.netkvm & ~VirtioNet.Feature.guestTSO4 & ~VirtioNet.Feature.guestTSO6, UInt8(0x18), UInt8(2)),
        (
            VirtioNetTests.netkvm
                & ~(VirtioNet.Feature.guestTSO4 | VirtioNet.Feature.guestTSO6 | VirtioNet.Feature.guestChecksum),
            UInt8(0x18), UInt8(0)
        ),
        (VirtioNetTests.netkvm, UInt8(0x98), UInt8(2)),
    ])
    func segmentsFramesForDriversThatCannotTakeThemWhole(features: UInt64, flags: UInt8, valid: UInt8) {
        start(features)
        post(48, buffersOf: 1526)
        let frame = Self.coalesced(flags: flags)
        receive([frame])
        let segments = received()
        #expect(segments.count == 40)
        var payload: [UInt8] = []
        for segment in segments {
            #expect(segment[0] == valid && segment[1] == 0, "flags and GSO type")
            let frame = Array(segment[12...])
            #expect(frame.count <= 1514 && TestFrames.checksumsHold(frame))
            payload += frame[66...]
        }
        #expect(payload == Array(frame[66...]))
        #expect(segments.first?[12 + 47] == flags & ~0x09, "CWR stays on the first, FIN and PSH go to the last")
    }

    // Small frames are TCP or UDP checked by vmnet, and DATA_VALID; others come as they are.
    @Test func marksVerifiedFramesDataValid() {
        start(Self.netkvm)
        post(4, buffersOf: 1526)
        let arp = TestFrames.gateway + TestFrames.guest + [0x08, 0x06] + [UInt8](repeating: 1, count: 46)
        let frames = [
            TestFrames.tcp(TestFrames.TCP(payload: TestFrames.payload(100))), TestFrames.udp(TestFrames.payload(30)),
            arp,
        ]
        receive(frames)
        let delivered = received()
        #expect(delivered.map { $0[0] } == [2, 2, 0])
        #expect(delivered.map { Array($0[12...]) } == frames)
    }

    @Test func followsTheDriversOffloadCommands() {
        start(Self.netkvm & ~VirtioNet.Feature.guestTSO6)
        let offloads = Self.offloadsCommand
        #expect(command(offloads(VirtioNet.Feature.guestChecksum)) == 0, "VIRTIO_NET_OK")
        post(48, buffersOf: 65574, inPages: true)
        receive([Self.coalesced()])
        #expect(received().count == 40, "segments, without TSO")

        #expect(command(offloads(VirtioNet.Feature.guestChecksum | VirtioNet.Feature.guestTSO4)) == 0)
        receive([Self.coalesced()])
        #expect(received().map { $0[1] } == [1], "whole, with TSO again")

        #expect(command(offloads(VirtioNet.Feature.guestTSO6)) == 1, "VIRTIO_NET_ERR: not taken")
        #expect(command(offloads(1 << 61)) == 1, "nor offered")
        #expect(command([0, 0, 1]) == 1, "VIRTIO_NET_CTRL_RX is not offered")
        #expect(command([5, 0, 0]) == 1, "too short")

        start(Self.netkvm & ~VirtioNet.Feature.controlGuestOffloads)
        #expect(command(offloads(VirtioNet.Feature.guestChecksum)) == 1, "not without CTRL_GUEST_OFFLOADS")
    }

    // The device cuts frames before it takes its lock to write them, by the offloads the driver had when it read them:
    // a frame read with TSO, written after the driver turned TSO off, comes in segments.
    @Test func writesAFrameByTheOffloadsTheDriverHasThen() {
        start(Self.netkvm)
        post(48, buffersOf: 65574, inPages: true)
        network.state.withLock { $0.blocksNextRead = true }
        network.arrive([Self.coalesced()])
        #expect(network.entered.wait(timeout: .now() + 10) == .success)
        #expect(command(Self.offloadsCommand(VirtioNet.Feature.guestChecksum)) == 0)
        network.gate.signal()
        device.drain()
        let segments = received()
        #expect(segments.count == 40)
        #expect(segments.allSatisfy { $0[1] == 0 && TestFrames.checksumsHold(Array($0[12...])) })
    }

    // A driver waits for the answer to a command, which comes though a pass that receives is busy.
    @Test func answersCommandsWhileItReceives() {
        start(Self.netkvm)
        post(2, buffersOf: 1526)
        network.state.withLock { $0.blocksNextRead = true }
        network.arrive([TestFrames.udp(TestFrames.payload(64))])
        #expect(network.entered.wait(timeout: .now() + 10) == .success)
        let ack = driver.room(1)
        driver.post(
            on: 2, readable: [driver.buffer(Self.offloadsCommand(VirtioNet.Feature.guestChecksum))], writable: [ack])
        driver.notify(2)
        #expect(driver.used(on: 2).map(\.written) == [1])
        #expect(driver.read(ack) == [0])
        network.gate.signal()
        device.drain()
        #expect(received().count == 1)
    }

    // Frames wait in the link while the driver has no buffers; once it gives some they come with one interrupt.
    @Test func readsTheLinkOnlyForTheBuffersTheDriverGave() {
        start(Self.linux, vectors: true)
        let frames = (0..<3).map { TestFrames.udp(TestFrames.payload(10 + $0)) }
        receive(frames)
        #expect(network.state.withLock { $0.reads } == 0)
        post(4, buffersOf: 1526)
        #expect(received().map { Array($0[12...]) } == frames)
        #expect(driver.messages == [101], "one interrupt on the receive queue's vector")
    }

    // A reset while a frame is read from the link, and a new start with new buffers: the frame reaches neither the
    // buffers the driver took back nor the new ones.
    @Test func writesNothingAfterAReset() throws {
        start(Self.netkvm)
        let buffers = post(2, buffersOf: 1526)
        network.state.withLock { $0.blocksNextRead = true }
        network.arrive([TestFrames.udp(TestFrames.payload(64))])
        #expect(network.entered.wait(timeout: .now() + 10) == .success)
        driver.start(features: Self.netkvm, queueSizes: [256, 256, 16])
        let fresh = (0..<2).map { _ in driver.room(1526) }
        for buffer in fresh {
            driver.post(on: 0, writable: [buffer])
        }
        driver.notify(0)
        network.gate.signal()
        device.drain()
        #expect(driver.usedIndex(on: 0) == 0)
        #expect((buffers.map { $0[0] } + fresh).allSatisfy { driver.read($0).allSatisfy { $0 == 0 } })
    }

    // Torn down while a pass reads the link: nothing reaches guest memory, and no interrupt is raised.
    @Test func writesNothingOnceStopped() {
        start(Self.netkvm, vectors: true)
        let buffers = post(2, buffersOf: 1526)
        network.state.withLock { $0.blocksNextRead = true }
        network.arrive([TestFrames.udp(TestFrames.payload(64))])
        #expect(network.entered.wait(timeout: .now() + 10) == .success)
        let device = device
        let stopped = DispatchSemaphore(value: 0)
        // Not DispatchQueue.global(): it starts nothing while synchronous tests hold a cooperative thread per CPU.
        Thread {
            device.stop()
            stopped.signal()
        }.start()
        // `stop` marks the device before it waits for the pass.
        let deadline = ContinuousClock.now + .seconds(5)
        while device.deviceLock.withLock({ device.isDriverReady }), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        network.gate.signal()
        #expect(stopped.wait(timeout: .now() + 10) == .success)
        network.arrive([TestFrames.udp(TestFrames.payload(65))])
        driver.post(
            on: 1,
            readable: [driver.buffer(TestFrames.header()), driver.buffer(TestFrames.udp(TestFrames.payload(66)))])
        driver.notify(1)
        device.drain()
        #expect(driver.usedIndex(on: 0) == 0 && driver.usedIndex(on: 1) == 0)
        #expect(buffers.allSatisfy { driver.read($0[0]).allSatisfy { $0 == 0 } })
        #expect(driver.messages.isEmpty && network.frames.isEmpty)
    }

    // vmnet calls the device again and again while frames wait unread, so the device listens to the link only while it
    // waits for frames: with buffers, and no frame held.
    @Test func listensToTheLinkOnlyWhileItWaitsForFrames() {
        start(Self.netkvm)
        #expect(!network.isListened, "no buffers")
        post(2, buffersOf: 1526)
        #expect(network.isListened)
        let frames = (0..<3).map { TestFrames.udp(TestFrames.payload(20 + $0)) }
        receive(frames)
        #expect(received().count == 2)
        #expect(!network.isListened, "a frame waits, and no buffer")
        let reads = network.state.withLock { $0.reads }
        network.arrive([TestFrames.udp(TestFrames.payload(30))])
        device.drain()
        #expect(network.state.withLock { $0.reads } == reads)
        post(3, buffersOf: 1526)
        #expect(received().count == 2)
        #expect(network.isListened, "a buffer left")
    }

    // More frames than buffers: the rest wait in the link until the driver gives more, and come in order, once each.
    @Test func readsTheRestOnceTheDriverGivesMoreBuffers() {
        start(Self.netkvm)
        post(2, buffersOf: 1526)
        let frames = (0..<3).map { TestFrames.udp(TestFrames.payload(20 + $0)) }
        receive(frames)
        #expect(received().map { Array($0[12...]) } == Array(frames.prefix(2)))
        #expect(network.state.withLock { $0.waiting.count } == 1)
        post(2, buffersOf: 1526)
        #expect(received().map { Array($0[12...]) } == [frames[2]])
    }

    // A frame cut into segments waits halfway for buffers, and goes on where it stopped.
    @Test func resumesASegmentedFrameWhereItStopped() {
        start(Self.netkvm & ~(VirtioNet.Feature.guestTSO4 | VirtioNet.Feature.guestTSO6))
        post(16, buffersOf: 1526)
        let frame = Self.coalesced()
        receive([frame])
        var segments = received()
        #expect(segments.count == 16)
        #expect(!network.isListened, "it holds a frame")
        post(24, buffersOf: 1526)
        segments += received()
        #expect(segments.count == 40)
        #expect(segments.map { TestFrames.read32(Array($0[12...]), 38) } == (0..<40).map { 5000 + UInt32($0 * 1448) })
        #expect(segments.flatMap { $0[(12 + 66)...] } == Array(frame[66...]))
    }

    // With mergeable buffers a frame waits until there are enough for all of it.
    @Test func waitsForEnoughMergeableBuffers() {
        start(Self.linux)
        post(5, buffersOf: 4096)
        let frame = Self.coalesced()
        receive([frame])
        #expect(received().isEmpty)
        post(10, buffersOf: 4096)
        let parts = received()
        #expect(parts.count == 15)
        #expect(Array(parts.flatMap(\.self).dropFirst(12 + 54)) == Array(frame.dropFirst(54)))
    }

    // Without mergeable buffers a frame that the buffer cannot hold is dropped, and the buffer takes the next.
    @Test func dropsAFrameLargerThanItsBuffer() {
        start(Self.netkvm)
        post(1, buffersOf: 1526)
        let small = TestFrames.udp(TestFrames.payload(30))
        receive([Self.coalesced(), small])
        #expect(received().map { Array($0[12...]) } == [small])
        #expect(network.state.withLock { $0.waiting.isEmpty })
    }

    // Buffers and frames the driver gave before DRIVER_OK are used once it sets it (3.1.1).
    @Test func usesWhatTheDriverGaveBeforeItWasReady() {
        driver.start(features: Self.netkvm, queueSizes: [256, 256, 16], ready: false)
        let waiting = TestFrames.udp(TestFrames.payload(40))
        network.arrive([waiting])
        driver.post(on: 0, writable: [driver.room(1526)])
        let frame = TestFrames.udp(TestFrames.payload(41))
        driver.post(on: 1, readable: [driver.buffer(TestFrames.header()), driver.buffer(frame)])
        driver.notify(0)
        driver.notify(1)
        device.drain()
        #expect(network.frames.isEmpty && driver.usedIndex(on: 0) == 0, "nothing before DRIVER_OK")
        driver.setCommon(0x14, 15, width: 1)
        device.drain()
        #expect(network.frames == [frame])
        #expect(received().map { Array($0[12...]) } == [waiting])
    }

    // A chain the driver described wrongly, on any queue, makes the device need a reset (2.1.2).
    @Test(arguments: [0, 1, 2])
    func needsAResetAfterAMalformedChain(queue: Int) {
        start(Self.netkvm, vectors: true)
        let outside = VirtioDriver.Buffer(address: 0x1000, length: 64)
        if queue == 0 {
            driver.post(on: queue, writable: [outside])
        } else {
            driver.post(on: queue, readable: [outside])
        }
        driver.notify(queue)
        device.drain()
        #expect(driver.common(0x14, width: 1) & 64 != 0, "DEVICE_NEEDS_RESET")
        #expect(driver.messages == [100], "a configuration change")
    }

    // MARK: - Notifications

    // Chains returned together get one notification, here on a driver without the event index, which would get one
    // for each chain returned alone (2.7.7.2).
    @Test func notifiesOncePerPass() {
        start(Self.linux & ~VirtioPCIFunction.eventIndex, vectors: true)
        let frames = (0..<3).map { TestFrames.udp(TestFrames.payload(10 + $0)) }
        _ = send(frames.map { (TestFrames.header(), $0) })
        #expect(driver.messages == [102], "the transmit queue's vector")
        post(4, buffersOf: 1526)
        receive(frames)
        #expect(received().count == 3)
        #expect(driver.messages == [102, 101], "the receive queue's")
    }

    // With the event index the device notifies once the used index passes used_event, and not before (2.7.10).
    @Test func waitsForTheUsedEvent() {
        start(Self.linux, vectors: true)
        post(8, buffersOf: 1526)
        #expect(driver.availableEvent(on: 0) == 8, "the next buffer's notification")
        driver.setUsedEvent(4, on: 0)
        let frames = (0..<6).map { TestFrames.udp(TestFrames.payload(10 + $0)) }
        receive(Array(frames.prefix(3)))
        #expect(received().count == 3 && driver.messages.isEmpty)
        receive(Array(frames.suffix(3)))
        #expect(received().count == 3 && driver.messages == [101])
    }

    // The buffers of a frame reach the driver together: the used index never counts part of them (5.1.6.4.1). A thread
    // reads it as a driver polling the ring does, and gives up its core between reads that saw no change.
    @Test func returnsTheBuffersOfAFrameTogether() {
        start(Self.linux)
        post(240, buffersOf: 4096)
        let memory = driver.memory
        let address = driver.usedIndexAddress(on: 0)
        let seen = Mutex<[UInt16]>([])
        let watching = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let watcher = Thread {
            let deadline = Date.now.addingTimeInterval(20)
            var last: UInt16 = 0
            var reads = 0
            watching.signal()
            while last != 240 {
                atomicMemoryFence(ordering: .acquiring)
                let index = memory.load(UInt16.self, at: address) ?? 0
                if index != last {
                    seen.withLock { $0.append(index) }
                    last = index
                } else {
                    sched_yield()
                }
                reads += 1
                if reads % 4096 == 0, Date.now > deadline { break }
            }
            done.signal()
        }
        watcher.start()
        watching.wait()
        // 16 frames of 15 pages each.
        receive([[UInt8]](repeating: Self.coalesced(), count: 16))
        #expect(done.wait(timeout: .now() + 30) == .success)
        #expect(received().count == 240)
        let indices = seen.withLock { $0 }
        #expect(indices.last == 240 && indices.allSatisfy { $0 % 15 == 0 }, "\(indices)")
    }

    // MARK: - Link

    // A move to another network: the link goes down with a configuration change, frames go to the new link only, and
    // it comes up again with another change.
    @Test func goesDownAndUpWhenItMovesToAnotherLink() async throws {
        start(Self.netkvm, vectors: true)
        post(4, buffersOf: 1526)
        let generation = driver.common(0x15, width: 1)
        let next = FakeLink()
        device.replaceLink(next.link)
        #expect(driver.configuration(6, width: 2) == 0)
        #expect(driver.common(0x15, width: 1) == generation + 1)
        #expect(driver.messages == [100], "the configuration's vector")
        let frame = TestFrames.udp(TestFrames.payload(20))
        _ = send([(TestFrames.header(), frame)])
        #expect(network.frames.isEmpty && next.frames.isEmpty, "nothing goes while the link is down")
        let arriving = TestFrames.udp(TestFrames.payload(21))
        next.arrive([arriving])
        device.drain()
        #expect(driver.usedIndex(on: 0) == 0 && next.state.withLock { $0.reads } == 0, "nor comes")
        #expect(!next.isListened)

        // The frame that waited comes once the link is up.
        let deadline = ContinuousClock.now + .seconds(5)
        while driver.usedIndex(on: 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(received().map { Array($0[12...]) } == [arriving])
        #expect(next.isListened)
        let later = TestFrames.udp(TestFrames.payload(22))
        next.arrive([later])
        device.drain()
        #expect(received().map { Array($0[12...]) } == [later], "the new link tells the device of its frames")
        #expect(driver.configuration(6, width: 2) == 1)
        #expect(driver.common(0x15, width: 1) == generation + 2)
        #expect(driver.messages.filter { $0 == 100 } == [100, 100])
        _ = send([(TestFrames.header(), frame)])
        #expect(next.frames == [frame] && network.frames.isEmpty)
        let reads = network.state.withLock { $0.reads }
        network.arrive([frame])
        device.drain()
        #expect(network.state.withLock { $0.reads } == reads, "the previous link is not read")
    }

    // vmnet tells the link of frames on its own queue, at no QoS the guest's work has: the pass that reads them still
    // runs at the vCPUs' (ADR-0070).
    @Test func receivesAtUserInitiatedQoS() {
        start(Self.netkvm)
        post(2, buffersOf: 1526)
        network.state.withLock { $0.readQoS = [] }
        let network = network
        let caller = Mutex<DispatchQoS.QoSClass?>(nil)
        let arrived = DispatchSemaphore(value: 0)
        Thread {
            caller.withLock { $0 = DispatchQoS.QoSClass(rawValue: qos_class_self()) }
            network.arrive([TestFrames.udp(TestFrames.payload(20))])
            arrived.signal()
        }.start()
        #expect(arrived.wait(timeout: .now() + 5) == .success)
        let deadline = Date.now.addingTimeInterval(5)
        while received().isEmpty, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(caller.withLock { $0 } == .default)
        let seen = network.state.withLock { $0.readQoS }
        #expect(!seen.isEmpty && seen.allSatisfy { $0 == .userInitiated }, "\(seen)")
    }
}

// The machine's PCI device numbers, and its host bridge.
@Suite struct PCISlotsTests {
    @Test func keepsEachDeviceInItsSlot() throws {
        let slots = try #require(PCISlots(diskCount: 1))
        #expect(PCISlots.usb == 1)
        #expect(slots.disk(0) == 2)
        // The display's slot is the one installation gives it, which runs without a network, and the network's does
        // not depend on a display. The file system came after them, so that they kept theirs (ADR-0043).
        #expect(slots.display == 3 && slots.network == 4 && slots.fileSystem == 5)
        #expect(PCISlots(diskCount: 2)?.network == 5)
        // The bus has 32 device numbers, so 27 disks at most.
        let full = try #require(PCISlots(diskCount: 27))
        #expect(full.disk(26) == 28 && full.display == 29 && full.network == 30 && full.fileSystem == 31)
        #expect(PCISlots(diskCount: 28) == nil)
    }

    // A start without a network leaves its slot empty; the GPU and the file system stay where the guest knows them.
    @Test func aMachineWithoutANetworkKeepsTheOtherSlots() throws {
        let slots = try #require(PCISlots(diskCount: 1))
        let host = PCIHost(devices: [
            slots.display: BARFunction(vendor: 0x1AF4, device: 0x1050, classCode: 0x03_8000),
            slots.fileSystem: BARFunction(vendor: 0x1AF4, device: 0x105A, classCode: 0x01_8000),
        ])
        #expect(host.read(at: UInt64(slots.display) << 15, width: 4) == 0x1050_1AF4)
        #expect(host.read(at: UInt64(slots.fileSystem) << 15, width: 4) == 0x105A_1AF4)
        #expect(host.read(at: UInt64(slots.network) << 15, width: 4) == 0xFFFF_FFFF)
    }

    @Test func answersAtTheDeviceNumbersItWasGiven() {
        let function = BARFunction(vendor: 0x1AF4, device: 0x1041, classCode: 0x02_0000)
        let host = PCIHost(devices: [4: function])
        #expect(host.read(at: 0, width: 4) == 0x0008_1B36, "the host bridge")
        #expect(host.read(at: 0x2C, width: 4) == 0x1101_1AF4, "with OSMates' subsystem")
        #expect(host.read(at: 4 << 15, width: 4) == 0x1041_1AF4)
        #expect(host.read(at: 4 << 15 | 0x2C, width: 4) == 0x1101_1AF4)
        #expect(host.read(at: 3 << 15, width: 4) == 0xFFFF_FFFF, "nothing in slot 3")
    }

    // A function whose BAR 0 answers a read with 0xB000 plus the offset, and keeps what is written to it.
    final class BARFunction: PCIFunction, StatefulDevice, @unchecked Sendable {
        let written = Mutex<[UInt64]>([])

        init(vendor: UInt16 = 0x1B36, device: UInt16 = 0x0010, classCode: UInt32 = 0x01_0802) {
            super.init(
                vendor: vendor, device: device, classCode: classCode, bars: [0: BAR(size: 0x4000, is64Bit: false)])
        }

        func capture() -> DeviceState {
            .hostBridge(capturedFunction())
        }

        func restore(_ state: DeviceState) throws {
            guard case .hostBridge(let saved) = state else { throw DeviceState.mismatch("a test function", state) }
            try restoreFunction(saved)
        }

        override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 { 0xB000 | offset }

        override func writeBAR(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) {
            written.withLock { $0.append(value) }
        }
    }

    // The window finds a BAR where the last configuration write or reset left it.
    @Test func routesTheMemoryWindowToTheBARs() {
        let function = BARFunction()
        let host = PCIHost(devices: [2: function])
        let window = PCIMemoryWindow(host: host)
        let header: UInt64 = 2 << 15
        host.write(MemoryMap.pciMemory + 0x4000, at: header + 0x10, width: 4)
        #expect(window.read(at: 0x4010, width: 4) == 0, "memory decoding is off")
        host.write(0b10, at: header + 0x04, width: 2)
        #expect(window.read(at: 0x4010, width: 4) == 0xB010)
        window.write(5, at: 0x4020, width: 4)
        #expect(function.written.withLock { $0 } == [5])

        host.write(MemoryMap.pciMemory + 0x8000, at: header + 0x10, width: 4)
        #expect(window.read(at: 0x4010, width: 4) == 0, "the BAR moved")
        #expect(window.read(at: 0x8010, width: 4) == 0xB010)
        host.write(0, at: header + 0x04, width: 2)
        #expect(window.read(at: 0x8010, width: 4) == 0)

        host.write(0b10, at: header + 0x04, width: 2)
        host.reset()
        #expect(window.read(at: 0x8010, width: 4) == 0, "a reset unassigns the BAR")
        window.write(6, at: 0x8020, width: 4)
        #expect(function.written.withLock { $0 } == [5])
    }
}

// The Internet checksum against RFC 1071's example, and TCP segmentation's headers.
@Suite struct EthernetFramesTests {
    @Test func sumsAsRFC1071Does() {
        let bytes: [UInt8] = [0x00, 0x01, 0xF2, 0x03, 0xF4, 0xF5, 0xF6, 0xF7]
        let sum = bytes.withUnsafeBytes { InternetChecksum.fold(InternetChecksum.add($0)) }
        #expect(sum == 0xDDF2)
        let odd = [UInt8](bytes.dropLast())
        #expect(
            odd.withUnsafeBytes { InternetChecksum.fold(InternetChecksum.add($0)) }
                == TestFrames.fold(TestFrames.sum(odd)))
    }

    @Test func readsTheHeadersOfTaggedAndFragmentedFrames() throws {
        let tagged = TestFrames.tcp(TestFrames.TCP(options: TestFrames.timestamp), tagged: true)
        let headers = try #require(tagged.withUnsafeBytes { FrameHeaders($0) })
        #expect(headers.network == 18 && headers.transport == .tcp(headerLength: 32) && !headers.isFragment)
        let fragment = TestFrames.udpFragment(TestFrames.payload(8), datagramLength: 100)
        let fragmentHeaders = try #require(fragment.withUnsafeBytes { FrameHeaders($0) })
        #expect(fragmentHeaders.isFragment && fragmentHeaders.transport == .other)
        #expect([UInt8](repeating: 0, count: 60).withUnsafeBytes { FrameHeaders($0) } == nil, "not IP")
    }
}
