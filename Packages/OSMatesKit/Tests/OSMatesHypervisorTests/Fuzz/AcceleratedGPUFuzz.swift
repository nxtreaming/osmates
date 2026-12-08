import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesTesting

@testable import OSMatesHypervisor

// The accelerated GPU on the engine as a driver reaches it (ADR-0193): virgl requests with blobs, contexts and fences on
// the control and cursor queues through the transport, BAR 2 placed, moved and turned off, new display sizes and the
// display event; besides what a driver does to any virtio device. Each input drives a Linux guest's device on the Mac's
// 16 KiB pages and on the 4 KiB ones its machine takes for a driver without blob alignment, and a Windows guest's on
// 4 KiB pages, which offers Direct3D too. The host-visible region's pages stay whole, inside the high window and over
// nothing else, and none is left in the guest's addresses once the device stops.
enum AcceleratedGPUFuzz {
    enum Operation: Int, CaseIterable {
        case request, bar, decoding, preferred, clear, signal, finish
    }

    static let window = MemoryMap.highPCIMemory(memorySize: 1 << 30)
    static let places: [UInt64] = [
        window.lowerBound, window.lowerBound + (4 << 30), window.upperBound, window.lowerBound + 16384, 0x1000_0000,
        0xFFFF_FFFF_0000_0000,
    ]
    static let limits = GPULimits(
        resources: 8, resourceBytes: 1 << 22, contexts: 3, backingEntries: 16, requestBytes: 4096,
        mappedBytes: 1 << 20, serverContexts: 2)
    static let types: [UInt32] = [
        0x0100, 0x0101, 0x0102, 0x0103, 0x0104, 0x0105, 0x0106, 0x0107, 0x0108, 0x0109, 0x010A, 0x010C, 0x010D,
        0x0200, 0x0201, 0x0202, 0x0203, 0x0204, 0x0205, 0x0206, 0x0207, 0x0208, 0x0209, 0x0300, 0x0301,
    ]
    static let values: [UInt32] = [0, 1, 2, 4, 16, 32, 64, 1024, 4096, 16384, 32768, 0x8000_0000, 0xFFFF_FFFF]
    static let sizes = [(1280, 800), (1920, 1200), (640, 480), (100, 100)]

    static let target = FuzzTarget(
        name: "virtio-gpu-3d", maximumSize: 4096,
        words: [0x0208, 0x010C, 16384, window.lowerBound, window.upperBound, VirtioFuzz.backing], seeds: seeds
    ) { bytes in
        let devices: [(GuestOperatingSystem, IPAGranule)] = [
            (.linux, .sixteenKiB), (.linux, .fourKiB), (.windows, .fourKiB),
        ]
        for (system, page) in devices {
            run(bytes, system: system, page: page.bytes)
        }
    }

    static func run(_ bytes: UnsafeRawBufferPointer, system: GuestOperatingSystem, page: UInt64) {
        var input = FuzzInput(bytes)
        let renderer = FakeGPURenderer()
        renderer.update {
            $0.capsets[4] = (0, 160)
            $0.capsets[7] = (0, 60)
        }
        let space = RecordedAddressSpace(page: page)
        let driving = VirtioFuzz.Driving(maximums: [256, 256], offered: UInt64(GPUFeatures.offered.rawValue))
        let display = DisplaySpec(width: 1280, height: 800)
        guard let initial = AcceleratedVirtioGPU.displays(display, count: 2, system: system) else {
            fatalError("virtio-gpu-3d: no EDID for the machine's display")
        }
        let gpu = VirglGPU(displays: initial, limits: limits, hostVisible: true, direct3D: system == .windows)
        do {
            try gpu.start { renderer }
        } catch {
            fatalError("virtio-gpu-3d: the fake renderer did not start")
        }
        let region = HostVisibleRegion(window: window, page: page, space: space.space)
        let framebuffer =
            system == .windows ? AcceleratedVirtioGPU.framebuffer(window: window, page: page, space: space.space) : nil
        let sender = driving.driver.interruptSender
        let device = AcceleratedVirtioGPU(
            memory: driving.driver.memory, ram: driving.driver, gpu: gpu, display: display, system: system,
            hostVisible: region, framebuffer: framebuffer, interruptLine: sender.line, sendMessage: sender.message)
        driving.driver.attach(device)
        while !input.isExhausted {
            let (common, specific) = VirtioFuzz.pick(&input, specific: Operation.allCases.count)
            if let common {
                driving.step(common, &input)
                continue
            }
            switch Operation.allCases[specific] {
            case .request:
                let queue = input.choice(2)
                let command = request(&input)
                let room = input.flag() ? 1056 : Int(input.integer(UInt16.self) % 2048)
                driving.post(on: queue, readable: [command], writable: room > 0 ? [room] : [], indirect: input.flag())
            case .bar:
                let place = input.flag() ? places[input.choice(places.count)] : input.integer(UInt64.self)
                // A Windows guest's BAR 0 is framebuffer memory too, beside the structures' BAR 4.
                let registers = framebuffer != nil ? [0x10, 0x18, 0x20] : [0x18]
                let register = registers[input.choice(registers.count)]
                device.writeConfiguration(place & 0xFFFF_FFFF, at: register, width: 4)
                device.writeConfiguration(place >> 32, at: register + 4, width: 4)
            case .decoding:
                device.writeConfiguration(input.flag() ? 0b110 : 0b100, at: 0x04, width: 2)
            case .preferred:
                let size = sizes[input.choice(sizes.count)]
                _ = device.setPreferredSize(DisplaySpec(width: size.0, height: size.1), scanout: input.choice(3))
            case .clear:
                let driver = driving.driver
                device.writeBAR(driver.structuresBAR, UInt64(input.byte()), at: driver.structures + 0x2004, width: 4)
            case .signal:
                let signals = input.flag()
                renderer.update { $0.signalsOnPoll = signals }
            case .finish:
                device.finishWork()
            }
            for (address, mapping) in space.current.mapped {
                precondition(
                    address >= window.lowerBound && address + mapping.length <= window.upperBound,
                    "virtio-gpu-3d: the region reached the guest outside its window, at \(address)")
            }
        }
        device.finishWork()
        device.stop()
        precondition(
            space.current.mapped.isEmpty && region.mapped.isEmpty && framebuffer?.mapped.isEmpty != false,
            "virtio-gpu-3d: the region's or the framebuffer's pages stayed in the guest's addresses after the stop")
        let violations = renderer.current.violations + space.current.violations
        precondition(violations.isEmpty, "virtio-gpu-3d: the renderer or the address space saw \(violations)")
    }

    // A command of a known type with fields a driver or a guest might pick, or raw bytes.
    static func request(_ input: inout FuzzInput) -> [UInt8] {
        guard input.flag() else { return input.bytes(upTo: 256) }
        let type = types[input.choice(types.count)]
        let fenced = input.flag()
        let ring = input.choice(8) == 0
        var bytes = V.words(type, (fenced ? 1 : 0) | (ring ? 2 : 0)) + V.bytes(UInt64(input.byte()))
        bytes += V.words(UInt32(input.choice(4)), UInt32(input.choice(66)))
        func field() -> UInt32 {
            switch input.choice(3) {
            case 0: UInt32(input.choice(5))
            case 1: values[input.choice(values.count)]
            default: input.integer(UInt32.self)
            }
        }
        func entries(_ count: Int) -> [UInt8] {
            (0..<count).flatMap { _ in
                let address =
                    input.flag()
                    ? VirtioFuzz.backing + UInt64(input.integer(UInt16.self)) * 16 % (1 << 20)
                    : input.integer(UInt64.self)
                return V.bytes(address) + V.words(input.flag() ? 16384 : field(), 0)
            }
        }
        switch type {
        case 0x0106:
            let count = input.choice(4)
            bytes += V.words(field(), input.flag() ? UInt32(count) : field()) + entries(count)
        case 0x010C:
            let count = input.choice(3)
            let size = input.flag() ? UInt64(input.choice(8) + 1) * 4096 : UInt64(field())
            bytes += V.words(field(), UInt32(input.choice(5)), UInt32(input.choice(9)), UInt32(count))
            bytes += V.bytes(UInt64(input.choice(4))) + V.bytes(size) + entries(count)
        case 0x0200:
            let name = Array("fuzz".utf8)
            bytes += V.words(UInt32(name.count), input.flag() ? UInt32(input.choice(8)) : field())
            bytes += name + [UInt8](repeating: 0, count: 64 - name.count)
        case 0x0208:
            let offset =
                input.flag()
                ? UInt64(input.choice(32)) * 16384
                : input.flag()
                    ? UInt64(input.choice(64)) * 4096
                    : input.integer(UInt64.self)
            bytes += V.words(field(), 0) + V.bytes(offset)
        case 0x0207:
            let words = (0..<input.choice(8)).map { _ in input.integer(UInt32.self) }
            bytes += V.words(input.flag() ? UInt32(words.count * 4) : field(), 0) + words.flatMap { V.bytes($0) }
        default:
            // The longest structure, a 3D resource's or transfer's, has 12 words after its header.
            for _ in 0..<(input.flag() ? 12 : input.choice(13)) {
                bytes += V.bytes(field())
            }
        }
        return input.choice(16) == 0 ? Array(bytes.dropLast()) : bytes
    }

    static var seeds: [FuzzSeed] {
        let specific = Operation.allCases.count
        func request(_ program: inout VirtioFuzz.Program, queue: Int = 0, _ bytes: [UInt8]) {
            program.specific(Operation.request.rawValue)
            program.program.choice(queue, of: 2)
            program.program.flag(false)
            program.program.bytes(bytes)
            program.program.flag(true)
            program.program.flag(false)
        }
        func place(_ program: inout VirtioFuzz.Program, _ index: Int) {
            program.specific(Operation.bar.rawValue)
            program.program.flag(true)
            program.program.choice(index, of: places.count)
        }

        // Linux's console and a desktop on two scanouts: display info and EDID, a framebuffer backed in guest RAM,
        // set on both scanouts, flushed, a cursor, a new size and its event.
        var desktop = VirtioFuzz.Program(specific: specific)
        desktop.start(sizes: [256, 16], vectors: true)
        request(&desktop, V.header(0x0100))
        request(&desktop, V.header(0x010A) + V.words(1, 0))
        request(&desktop, V.header(0x0101) + V.words(1, 2, 64, 32))
        request(
            &desktop, V.header(0x0106) + V.words(1, 1) + V.bytes(VirtioFuzz.backing) + V.words(8192, 0))
        request(&desktop, V.header(0x0103) + V.words(0, 0, 64, 32, 0, 1))
        request(&desktop, V.header(0x0103) + V.words(32, 0, 32, 32, 1, 1))
        request(&desktop, V.header(0x0105) + V.words(0, 0, 64, 32) + V.bytes(UInt64(0)) + V.words(1, 0))
        request(&desktop, V.header(0x0104) + V.words(0, 0, 64, 32, 1, 0))
        request(&desktop, queue: 1, V.header(0x0300) + V.words(1, 4, 4, 0, 1, 0, 0, 0))
        desktop.specific(Operation.preferred.rawValue)
        desktop.program.choice(1, of: sizes.count)
        desktop.program.choice(0, of: 3)
        request(&desktop, V.header(0x0100))
        desktop.specific(Operation.clear.rawValue)
        desktop.program.byte(1)
        desktop.specific(Operation.finish.rawValue)

        // Venus: a context through CONTEXT_INIT, a host blob mapped before the firmware places BAR 2, the BAR placed,
        // moved, turned off and on, left outside its window, a fenced submit on ring 0, an unmap and a reset.
        var blobs = VirtioFuzz.Program(specific: specific)
        blobs.start(sizes: [256, 16], vectors: true)
        request(&blobs, V.contextCreate(1, capset: 4))
        request(&blobs, V.createBlob(1, size: 16384))
        request(&blobs, V.createBlob(2, size: 32768))
        request(&blobs, V.mapBlob(1, at: 16384))
        place(&blobs, 0)
        request(&blobs, V.mapBlob(2, at: 4096))
        request(&blobs, V.mapBlob(2, at: 0))
        request(&blobs, V.mapBlob(2, at: 32768))
        place(&blobs, 1)
        blobs.specific(Operation.decoding.rawValue)
        blobs.program.flag(false)
        blobs.specific(Operation.decoding.rawValue)
        blobs.program.flag(true)
        place(&blobs, 2)
        place(&blobs, 0)
        blobs.specific(Operation.signal.rawValue)
        blobs.program.flag(true)
        var submit = V.header(0x0207, fence: 3, context: 1) + V.words(4, 0) + V.words(0)
        submit[4] |= 2
        request(&blobs, submit)
        request(&blobs, V.unmapBlob(1))
        blobs.specific(Operation.finish.rawValue)
        blobs.common(.reset)
        blobs.program.flag(true)

        // Requests a driver should not send: a blob off the pages, a map past the region, a context of an unknown
        // capability set, a request cut short.
        var refused = VirtioFuzz.Program(specific: specific)
        refused.start(sizes: [64, 64])
        request(&refused, V.contextCreate(1, capset: 9))
        request(&refused, V.contextCreate(1, capset: 2))
        request(&refused, V.createBlob(1, size: 2048))
        request(&refused, V.createBlob(1, size: 4096))
        request(&refused, V.mapBlob(1, at: GPULimits.hostVisibleSize))
        request(&refused, Array(V.header(0x0100, fence: 1).prefix(20)))
        return [
            FuzzSeed("desktop", desktop.program.bytes), FuzzSeed("blobs", blobs.program.bytes),
            FuzzSeed("refused", refused.program.bytes),
        ]
    }
}
