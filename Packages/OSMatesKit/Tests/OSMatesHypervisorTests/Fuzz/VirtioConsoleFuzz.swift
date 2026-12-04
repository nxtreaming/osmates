import Foundation
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// `virtio-console`: hvc0 as a driver and the host's typed input reach it (ADR-0223).
enum VirtioConsoleFuzz {
    enum Operation: Int, CaseIterable {
        case transmit, receive, input, restore
    }

    static let rooms = [1, 64, 4096, 0x1_0000]

    static let target = FuzzTarget(
        name: "virtio-console", maximumSize: 4096, words: [3, 1, 64, 4096, 0x1_0000, 1 << 20], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let driving = VirtioFuzz.Driving(maximums: [128, 128], offered: 0)
        let sender = driving.driver.interruptSender
        let written = Mutex(0)
        func makeDevice() -> VirtioConsole {
            VirtioConsole(
                memory: driving.driver.memory, output: { bytes in written.withLock { $0 += bytes.count } },
                interruptLine: sender.line, sendMessage: sender.message)
        }
        var device = makeDevice()
        driving.driver.attach(device)
        defer { device.stop() }
        var sent = 0
        // A poke, a register or a reset can leave used entries the device never wrote, so they end the checks.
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
                let line = input.bytes(upTo: 512)
                guard !line.isEmpty else { continue }
                if driving.post(
                    on: VirtioConsole.Queue.transmit, readable: [line], writable: [], indirect: input.flag())
                {
                    sent += line.count
                }
            case .receive:
                for _ in 0...input.choice(8) {
                    let room = input.flag() ? rooms[input.choice(rooms.count)] : Int(input.integer(UInt16.self)) + 1
                    driving.post(
                        on: VirtioConsole.Queue.receive, readable: [], writable: [room], indirect: input.flag(),
                        notify: false)
                }
                if driving.queues > 0 { driving.driver.notify(VirtioConsole.Queue.receive) }
            case .input:
                device.receive(Data(input.bytes(upTo: 1024)))
            case .restore:
                device.quiesce()
                guard case .console(var saved) = device.capture() else {
                    fatalError("virtio-console: another device's state")
                }
                // A buffer whose descriptors the guest changed after the device took it is refused (ADR-0103 point 9).
                saved.receiveHeads.removeAll { head in
                    device.deviceLock.withLock {
                        (try? device.queues[VirtioConsole.Queue.receive].heldChain(
                            from: head, in: driving.driver.memory)) == nil
                    }
                }
                let restored = makeDevice()
                do {
                    try restored.restore(.console(saved))
                } catch {
                    fatalError("virtio-console: a state the device saved did not restore: \(error)")
                }
                device.stop()
                device = restored
                driving.driver.takeUp(restored)
                restored.resume()
            }
            if trusted {
                check(driving, sent: sent, written: written.withLock { $0 })
            }
        }
    }

    // The device never writes past a receive buffer, and passes on no more than the guest transmitted.
    static func check(_ driving: VirtioFuzz.Driving, sent: Int, written: Int) {
        guard written <= sent else { fatalError("virtio-console: \(written) bytes out of \(sent) transmitted") }
        guard driving.queues > VirtioConsole.Queue.receive else { return }
        let driver = driving.driver
        for (head, count) in driver.used(on: VirtioConsole.Queue.receive) {
            let room = driver.buffers(ofChain: head, on: VirtioConsole.Queue.receive).reduce(0) { $0 + $1.length }
            guard count <= room else { fatalError("virtio-console: \(count) bytes in a buffer of \(room)") }
        }
    }

    static var seeds: [FuzzSeed] {
        let specific = Operation.allCases.count
        // Linux's driver: receive buffers of a page, a line out, typed input in, a prompt out and a restore.
        var linux = VirtioFuzz.Program(specific: specific)
        linux.start(sizes: [128, 128], vectors: true)
        linux.specific(Operation.receive.rawValue)
        linux.program.choice(3, of: 8)
        for _ in 0..<4 {
            linux.program.flag(true)
            linux.program.choice(2, of: rooms.count)
            linux.program.flag(false)
        }
        linux.specific(Operation.transmit.rawValue)
        linux.program.bytes(Array("OSMATES_PROGRESS 50\r\n".utf8))
        linux.program.flag(false)
        linux.specific(Operation.transmit.rawValue)
        linux.program.bytes(Array("archlinux login: ".utf8))
        linux.program.flag(true)
        linux.specific(Operation.input.rawValue)
        linux.program.bytes(Array("root\n".utf8))
        linux.specific(Operation.restore.rawValue)
        linux.specific(Operation.input.rawValue)
        linux.program.bytes(Array("password\n".utf8))

        // Input before any buffer, then buffers of one byte.
        var early = VirtioFuzz.Program(specific: specific)
        early.specific(Operation.input.rawValue)
        early.program.bytes(Array("yes\n".utf8))
        early.start(sizes: [8, 8])
        early.specific(Operation.input.rawValue)
        early.program.bytes(Array("yes\n".utf8))
        early.specific(Operation.receive.rawValue)
        early.program.choice(7, of: 8)
        for _ in 0..<8 {
            early.program.flag(true)
            early.program.choice(0, of: rooms.count)
            early.program.flag(false)
        }
        return [FuzzSeed("linux", linux.program.bytes), FuzzSeed("early", early.program.bytes)]
    }
}
