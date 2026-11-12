import Foundation
import OSMatesTesting

@testable import OSMatesHypervisor

// `virtio-vsock`: the socket device as a driver reaches it (VIRTIO 1.3, 5.10, ADR-0187), with packets the guest sends,
// receive and event buffers it gives, and the host's ends opening, giving, taking and closing without sockets. Every
// packet the device delivers is the host's to the guest's context and as long as its header says.
enum VirtioSocketFuzz {
    enum Operation: Int, CaseIterable {
        case transmit, receive, event, open, give, take, end, drop, restore
    }

    static let ports: [UInt32] = [1023, 22, 49152, 49153, 0, UInt32.max]
    static let rooms = [4096 + VsockHeader.size, VsockHeader.size, VsockHeader.size - 1, 100, 65_536 + 44]

    static let target = FuzzTarget(
        name: "virtio-vsock", maximumSize: 4096,
        words: [2, 3, 1023, 49152, 44, 4096, 65536, 1 << 18, VirtioSocket.streamFeature],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let driving = VirtioFuzz.Driving(maximums: [128, 128, 128], offered: VirtioSocket.streamFeature)
        let sender = driving.driver.interruptSender
        func makeDevice() -> VirtioSocket {
            VirtioSocket(memory: driving.driver.memory, interruptLine: sender.line, sendMessage: sender.message)
        }
        var device = makeDevice()
        driving.driver.attach(device)
        defer { device.stop() }
        var keys: [SocketConnections.Key] = []
        // The packets are checked while only the driver's first start and its notifications touched the rings: a poke,
        // a register or a reset can leave entries in the used ring that the device never wrote.
        var (started, trusted) = (false, true)
        while !input.isExhausted {
            let (common, specific) = VirtioFuzz.pick(&input, specific: Operation.allCases.count)
            if let common {
                if common == .start, !started {
                    started = true
                } else if common != .notify {
                    trusted = false
                }
                driving.step(common, &input)
                continue
            }
            switch Operation.allCases[specific] {
            case .transmit:
                let packet = Self.packet(&input, keys: keys)
                let cuts = (0..<input.choice(3)).map { _ in Int(input.integer(UInt16.self)) % max(1, packet.count) }
                let bounds = [0] + Set(cuts).sorted().filter { $0 > 0 } + [packet.count]
                let parts = zip(bounds, bounds.dropFirst()).map { Array(packet[$0..<$1]) }
                driving.post(on: VirtioSocket.Queue.transmit, readable: parts, writable: [], indirect: input.flag())
            case .receive:
                for _ in 0...input.choice(8) {
                    let room = input.flag() ? rooms[input.choice(rooms.count)] : Int(input.integer(UInt16.self)) + 1
                    driving.post(
                        on: VirtioSocket.Queue.receive, readable: [], writable: [room], indirect: input.flag(),
                        notify: false)
                }
                if driving.queues > 0 { driving.driver.notify(VirtioSocket.Queue.receive) }
            case .event:
                driving.post(on: VirtioSocket.Queue.event, readable: [], writable: [4], indirect: false)
            case .open:
                if let key = try? device.request(toPort: ports[input.choice(ports.count)], answered: { _ in }) {
                    keys.append(key)
                }
            case .give:
                guard !keys.isEmpty else { continue }
                let key = keys[input.choice(keys.count)]
                _ = device.give(Data(count: Int(input.integer(UInt16.self))), to: key)
            case .take:
                guard !keys.isEmpty else { continue }
                _ = device.take(from: keys[input.choice(keys.count)], upTo: Int(input.integer(UInt16.self)))
            case .end:
                guard !keys.isEmpty else { continue }
                device.hostEnded(keys[input.choice(keys.count)])
            case .drop:
                guard !keys.isEmpty else { continue }
                device.hostGone(keys[input.choice(keys.count)])
            case .restore:
                device.quiesce()
                guard case .socket(var saved) = device.capture() else {
                    fatalError("virtio-vsock: another device's state")
                }
                // A buffer whose descriptors the guest changed after the device took it is refused (ADR-0103 point 9).
                func valid(_ head: UInt16, on queue: Int) -> Bool {
                    device.deviceLock.withLock {
                        (try? device.queues[queue].heldChain(from: head, in: driving.driver.memory)) != nil
                    }
                }
                saved.receiveHeads.removeAll { !valid($0, on: VirtioSocket.Queue.receive) }
                saved.eventHeads.removeAll { !valid($0, on: VirtioSocket.Queue.event) }
                let restored = makeDevice()
                do {
                    try restored.restore(.socket(saved))
                } catch {
                    fatalError("virtio-vsock: a state the device saved did not restore: \(error)")
                }
                device.stop()
                device = restored
                driving.driver.takeUp(restored)
                restored.resume()
                keys = []
            }
            device.drain()
            if trusted {
                check(driving)
            }
        }
    }

    // A header the guest's driver could write, or fields as they come, and up to 4 KiB of payload.
    static func packet(_ input: inout FuzzInput, keys: [SocketConnections.Key]) -> [UInt8] {
        let payload = input.bytes(upTo: 4096)
        guard input.flag() else {
            return VsockHeader(
                sourceCID: input.integer(), destinationCID: input.integer(), sourcePort: input.integer(),
                destinationPort: input.integer(), length: input.integer(), type: input.integer(),
                operation: .readWrite, flags: input.integer(), bufferAllocation: input.integer(),
                forwardCount: input.integer()
            ).bytes.enumerated().map { index, byte in index == 30 ? input.byte() : byte } + payload
        }
        let key = keys.isEmpty || input.flag() ? nil : keys[input.choice(keys.count)]
        let operation = VsockHeader.Operation(rawValue: UInt16(input.choice(7) + 1)) ?? .readWrite
        let header = VsockHeader(
            sourceCID: input.flag() ? VirtioSocket.guestCID : 2, destinationCID: VirtioSocket.hostCID,
            sourcePort: key?.guest ?? ports[input.choice(ports.count)],
            destinationPort: key?.host ?? ports[input.choice(ports.count)],
            length: input.flag() ? UInt32(payload.count) : input.integer(), operation: operation,
            flags: UInt32(input.choice(4)), bufferAllocation: input.flag() ? 1 << 18 : input.integer(),
            forwardCount: input.integer())
        return header.bytes + payload
    }

    // What the device returned on the receive queue is a whole packet of the host's to the guest, no longer than the
    // buffer it went in.
    static func check(_ driving: VirtioFuzz.Driving) {
        guard driving.queues > VirtioSocket.Queue.receive else { return }
        let driver = driving.driver
        for (head, written) in driver.used(on: VirtioSocket.Queue.receive) {
            let buffers = driver.buffers(ofChain: head, on: VirtioSocket.Queue.receive)
            let room = buffers.reduce(0) { $0 + $1.length }
            guard written <= room else { fatalError("virtio-vsock: \(written) bytes in a buffer of \(room)") }
            guard written > 0 else { continue }
            let bytes = buffers.flatMap { driver.read($0) }.prefix(written)
            guard let header = VsockHeader(Array(bytes)) else {
                fatalError("virtio-vsock: a packet of \(written) bytes, shorter than its header")
            }
            guard header.sourceCID == VirtioSocket.hostCID, header.destinationCID == VirtioSocket.guestCID,
                Int(header.length) == written - VsockHeader.size,
                header.length == 0 || header.kind == .readWrite
            else { fatalError("virtio-vsock: the device sent \(header) in \(written) bytes") }
        }
    }

    static var seeds: [FuzzSeed] {
        let specific = Operation.allCases.count
        func packet(
            _ program: inout VirtioFuzz.Program, _ operation: VsockHeader.Operation, payload: [UInt8] = [],
            flags: Int = 0
        ) {
            program.specific(Operation.transmit.rawValue)
            program.program.bytes(payload)
            program.program.flag(true)
            program.program.flag(false)
            program.program.choice(0, of: 1)
            program.program.choice(Int(operation.rawValue) - 1, of: 7)
            program.program.flag(true)
            program.program.flag(true)
            program.program.choice(flags, of: 4)
            program.program.flag(true)
            program.program.integer(UInt32(0))
            program.program.choice(0, of: 3)
            program.program.flag(false)
        }

        // Linux's driver: its buffers, the host's connection to the agent accepted, bytes each way, the guest's close
        // and a restore.
        var linux = VirtioFuzz.Program(specific: specific)
        linux.start(sizes: [128, 128, 128], vectors: true)
        linux.specific(Operation.receive.rawValue)
        linux.program.choice(7, of: 8)
        for _ in 0..<8 {
            linux.program.flag(true)
            linux.program.choice(0, of: rooms.count)
            linux.program.flag(false)
        }
        for _ in 0..<4 {
            linux.specific(Operation.event.rawValue)
        }
        linux.specific(Operation.open.rawValue)
        linux.program.choice(0, of: ports.count)
        packet(&linux, .response)
        linux.specific(Operation.give.rawValue)
        linux.program.choice(0, of: 1)
        linux.program.integer(UInt16(9000))
        packet(&linux, .readWrite, payload: Array("hello".utf8))
        linux.specific(Operation.take.rawValue)
        linux.program.choice(0, of: 1)
        linux.program.integer(UInt16(4096))
        packet(&linux, .creditRequest)
        linux.specific(Operation.end.rawValue)
        linux.program.choice(0, of: 1)
        packet(&linux, .shutdown, flags: 3)
        linux.specific(Operation.restore.rawValue)

        // A guest that connects to the host, sends to nobody and resets what it never had.
        var stray = VirtioFuzz.Program(specific: specific)
        stray.start(sizes: [8, 8, 4])
        stray.specific(Operation.receive.rawValue)
        stray.program.choice(1, of: 8)
        for room in [0, 2] {
            stray.program.flag(true)
            stray.program.choice(room, of: rooms.count)
            stray.program.flag(false)
        }
        for operation in [VsockHeader.Operation.request, .readWrite, .reset, .creditUpdate] {
            stray.specific(Operation.transmit.rawValue)
            stray.program.bytes([1, 2, 3])
            stray.program.flag(true)
            stray.program.choice(Int(operation.rawValue) - 1, of: 7)
            stray.program.flag(true)
            stray.program.choice(0, of: ports.count)
            stray.program.choice(1, of: ports.count)
            stray.program.flag(true)
            stray.program.choice(0, of: 4)
            stray.program.flag(true)
            stray.program.integer(UInt32(0))
            stray.program.choice(0, of: 3)
            stray.program.flag(false)
        }
        return [FuzzSeed("linux", linux.program.bytes), FuzzSeed("stray", stray.program.bytes)]
    }
}
