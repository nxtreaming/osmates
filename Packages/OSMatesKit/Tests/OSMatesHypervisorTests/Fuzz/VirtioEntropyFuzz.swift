import Foundation
import OSMatesTesting

@testable import OSMatesHypervisor

// `virtio-entropy`: the request chains of Linux's virtio_rng and EDK2's VirtioRngDxe (ADR-0227).
enum VirtioEntropyFuzz {
    enum Operation: Int, CaseIterable {
        case request, restore
    }

    static let rooms = [1, 32, 64, 4096, VirtioEntropy.largestRequest + 1]

    static let target = FuzzTarget(
        name: "virtio-entropy", maximumSize: 4096, words: [4, 1, 32, 64, 4096, 0x1_0000], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let driving = VirtioFuzz.Driving(maximums: [64], offered: 0)
        let sender = driving.driver.interruptSender
        func makeDevice() -> VirtioEntropy {
            VirtioEntropy(memory: driving.driver.memory, interruptLine: sender.line, sendMessage: sender.message)
        }
        var device = makeDevice()
        driving.driver.attach(device)
        defer { device.stop() }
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
            case .request:
                for _ in 0...input.choice(4) {
                    let room = input.flag() ? rooms[input.choice(rooms.count)] : Int(input.integer(UInt16.self)) + 1
                    driving.post(
                        on: VirtioEntropy.Queue.request, readable: [], writable: [room], indirect: input.flag(),
                        notify: false)
                }
                if driving.queues > 0 { driving.driver.notify(VirtioEntropy.Queue.request) }
            case .restore:
                device.quiesce()
                let saved = device.capture()
                let restored = makeDevice()
                do {
                    try restored.restore(saved)
                } catch {
                    fatalError("virtio-entropy: a state the device saved did not restore: \(error)")
                }
                device.stop()
                device = restored
                driving.driver.takeUp(restored)
                restored.resume()
            }
            if trusted {
                check(driving)
            }
        }
    }

    // The device writes within each request's writable buffers, and no more than its limit.
    static func check(_ driving: VirtioFuzz.Driving) {
        guard driving.queues > VirtioEntropy.Queue.request else { return }
        let driver = driving.driver
        for (head, count) in driver.used(on: VirtioEntropy.Queue.request) {
            let room = driver.buffers(ofChain: head, on: VirtioEntropy.Queue.request).reduce(0) { $0 + $1.length }
            guard count <= min(room, VirtioEntropy.largestRequest) else {
                fatalError("virtio-entropy: \(count) bytes in a request of \(room)")
            }
        }
    }

    static var seeds: [FuzzSeed] {
        let specific = Operation.allCases.count
        // Linux's driver: one request of 64 bytes at a time, then a restore and another.
        var linux = VirtioFuzz.Program(specific: specific)
        linux.start(sizes: [64], vectors: true)
        for _ in 0..<2 {
            linux.specific(Operation.request.rawValue)
            linux.program.choice(0, of: 4)
            linux.program.flag(true)
            linux.program.choice(2, of: rooms.count)
            linux.program.flag(false)
            linux.specific(Operation.restore.rawValue)
        }

        // The firmware's: requests of 32 bytes without MSI-X, and one past the limit.
        var firmware = VirtioFuzz.Program(specific: specific)
        firmware.start(sizes: [64])
        firmware.specific(Operation.request.rawValue)
        firmware.program.choice(3, of: 4)
        for room in [1, 1, 1, rooms.count - 1] {
            firmware.program.flag(true)
            firmware.program.choice(room, of: rooms.count)
            firmware.program.flag(room == 1)
        }
        return [FuzzSeed("linux", linux.program.bytes), FuzzSeed("firmware", firmware.program.bytes)]
    }
}
