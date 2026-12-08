import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesGPU

// The virgl GPU's decoder and device against what a guest sends (ADR-0103).
enum GPUFuzzTargets {
    static let all: [FuzzTarget] = [VirglFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct GPUFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: GPUFuzzTargets.names))), arguments: GPUFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: GPUFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(GPUFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, GPUFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(GPUFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in GPUFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in GPUFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["GPUFuzzTests"] == GPUFuzzTargets.names)
    }
}

// Replies have headers and their own fences, in order; the renderer sees nothing fatal and lets no memory go that the
// guest still sees; the counters keep in limits.
enum VirglFuzz {
    enum Operation: Int, CaseIterable {
        case request
        case signal
        case poll
        case reset
        case virgl
        case fill
    }

    static let limits = GPULimits(
        resources: 8, resourceBytes: 1 << 22, contexts: 3, backingEntries: 16, requestBytes: 4096,
        mappedBytes: 1 << 17, serverContexts: 2)
    static let ram = 1 << 18
    static let region: UInt64 = 1 << 18
    static let types: [UInt32] = [
        0x0100, 0x0101, 0x0102, 0x0103, 0x0104, 0x0105, 0x0106, 0x0107, 0x0108, 0x0109, 0x010A, 0x0200, 0x0201, 0x0202,
        0x0203, 0x0204, 0x0205, 0x0206, 0x0207, 0x0300, 0x0301, 0x0208, 0x0209, 0x010C, 0x010D,
    ]
    static let values: [UInt32] = [
        0, 1, 2, 3, 4, 6, 7, 8, 16, 32, 64, 67, 256, 1024, 4096, 16384, 16385, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF,
    ]
    static let lengths: [UInt32] = [0, 1, 4096, 8192, 65536, UInt32(ram), 0xFFFF_FFFF]

    static let target = FuzzTarget(
        name: "virtio-gpu-virgl", maximumSize: 4096,
        words: [TestRAM.base, TestRAM.base + UInt64(ram), UInt64(GPUProtocol.largestBacking), 0xFFFF_FFFF], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let renderer = FakeGPURenderer()
        renderer.update {
            $0.capsets[4] = (0, 160)
            $0.capsets[7] = (0, 60)
        }
        let memory = TestRAM(size: ram)
        let shared = FakeGPUSharedMemory(size: region)
        renderer.region = shared
        let device = VirglDevice(
            renderer: renderer, width: 1280, height: 800, edid: [UInt8](repeating: 0, count: 128), limits: limits,
            hostVisible: true, direct3D: true)
        device.features = .offered
        device.sharedMemory = shared
        let log = DeliveryLog()
        var sequence = 0
        while !input.isExhausted {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .request:
                let queue: GPUQueue = input.choice(4) == 0 ? .cursor : .control
                let bytes = request(&input)
                sequence += 1
                let number = sequence
                let header = GPURequest.Header(Data(bytes))
                let isFenced = bytes.count >= GPURequest.Header.size && header.isFenced
                let deliver: @Sendable (Data) -> Void = { log.take(number, header, isFenced, $0) }
                do {
                    let decoded = try GPURequest(Data(bytes))
                    var backing: [GPUMemoryRegion]?
                    switch decoded.command {
                    case .attachBacking(_, let entries), .resourceCreateBlob(_, let entries):
                        backing = GPUMemoryRegion.map(entries, with: memory.map)
                    default:
                        break
                    }
                    device.execute(decoded, on: queue, backing: backing, deliver: deliver)
                } catch {
                    let response = (error as? GPURequestError)?.response ?? GPUResponse.unspecified
                    device.refuse(isFenced ? header : GPURequest.Header(type: 0), with: response, deliver: deliver)
                }
            case .signal:
                let fences = renderer.current.fences
                if !fences.isEmpty {
                    renderer.signal(fences[input.choice(fences.count)])
                }
            case .poll:
                device.poll()
                // The region answers what waits, now and then by refusing it.
                shared.answer(input.choice(3), refusing: input.choice(4) == 0)
            case .reset:
                device.reset()
                let state = renderer.current
                precondition(state.backings.isEmpty, "virtio-gpu-virgl: the renderer kept guest memory over a reset")
                precondition(
                    device.isResetting
                        || (state.resources.isEmpty && state.blobs.isEmpty && state.contexts.isEmpty),
                    "virtio-gpu-virgl: the renderer kept something over a reset")
            case .virgl:
                device.features = GPUFeatures(rawValue: UInt32(input.byte())).intersection(.offered)
                // What a render server may say of a map's caching, or what it should.
                let cache: UInt32 = input.flag() ? UInt32(input.byte()) : 1
                renderer.update { $0.mapCache = cache }
            case .fill:
                let offset = Int(input.integer(UInt16.self)) * 4 % ram
                memory.bytes.advanced(by: offset).initializeMemory(
                    as: UInt8.self, repeating: input.byte(), count: min(Int(input.byte()) * 16, ram - offset))
            }
            let counters = device.counters
            precondition(
                (0...limits.resourceBytes).contains(counters.resourceBytes)
                    && (0...limits.backingEntries).contains(counters.backingEntries)
                    && (0...limits.contexts).contains(counters.contexts)
                    && (0...min(limits.serverContexts, counters.contexts)).contains(counters.serverContexts)
                    && (0...limits.resources).contains(counters.resources)
                    && (0...limits.mappedBytes).contains(counters.mappedBytes),
                "virtio-gpu-virgl: the counters left their limits: \(counters)")
        }
        shared.answer()
        shared.answer()
        let violations = renderer.current.violations + shared.current.violations
        precondition(violations.isEmpty, "virtio-gpu-virgl: the renderer or the region saw \(violations)")
        device.reset()
        shared.answer()
        shared.answer()
    }

    // A command of a known type with fields from values a driver or a guest might pick, or raw bytes.
    static func request(_ input: inout FuzzInput) -> [UInt8] {
        guard input.flag() else { return input.bytes(upTo: 512) }
        let type = input.flag() ? types[input.choice(types.count)] : input.integer(UInt32.self)
        let fenced = input.flag()
        var bytes = GPURequests.words(type, fenced ? 1 : 0) + GPURequests.bytes(UInt64(input.integer(UInt16.self)))
        // Now and then a ring of the context, or one past the 64 it has.
        let ring = input.choice(8) == 0 ? UInt32(input.choice(66)) : nil
        if let ring {
            bytes[4] |= 2
        }
        bytes += GPURequests.words(UInt32(input.choice(4)), ring ?? 0)
        func field() -> UInt32 {
            switch input.choice(3) {
            case 0: UInt32(input.choice(5))
            case 1: values[input.choice(values.count)]
            default: input.integer(UInt32.self)
            }
        }
        let structure = GPUCommand.size(of: type) ?? 24
        switch type {
        case 0x0106:
            let count = input.choice(6)
            bytes += GPURequests.words(field(), input.flag() ? UInt32(count) : field())
            for _ in 0..<count {
                let address =
                    input.flag()
                    ? TestRAM.base + UInt64(input.integer(UInt16.self)) * 4 : input.integer(UInt64.self)
                bytes += GPURequests.bytes(address) + GPURequests.words(lengths[input.choice(lengths.count)], 0)
            }
        case 0x0200:
            let name = input.bytes(upTo: 70)
            bytes += GPURequests.words(input.flag() ? UInt32(name.count) : field(), input.flag() ? 0 : field())
            bytes += name + [UInt8](repeating: 0, count: max(0, 64 - name.count))
        case 0x010C:
            let count = input.choice(4)
            let size = input.flag() ? UInt64(input.choice(5)) * 16384 : UInt64(lengths[input.choice(lengths.count)])
            bytes += GPURequests.words(field(), UInt32(input.choice(5)), UInt32(input.choice(9)))
            bytes += GPURequests.words(input.flag() ? UInt32(count) : field())
            bytes += GPURequests.bytes(UInt64(input.choice(4))) + GPURequests.bytes(size)
            for _ in 0..<count {
                let address =
                    input.flag()
                    ? TestRAM.base + UInt64(input.integer(UInt16.self)) * 4 : input.integer(UInt64.self)
                bytes += GPURequests.bytes(address) + GPURequests.words(lengths[input.choice(lengths.count)], 0)
            }
        case 0x0208:
            let offset = input.flag() ? UInt64(input.choice(18)) * 16384 : UInt64(input.choice(64)) * 4096
            bytes += GPURequests.words(field(), 0)
            bytes += GPURequests.bytes(input.flag() ? offset : input.integer(UInt64.self))
        case 0x0207:
            let words = input.flag() ? stream(&input) : (0..<input.choice(16)).map { _ in input.integer(UInt32.self) }
            bytes += GPURequests.words(input.flag() ? UInt32(words.count * 4) : field(), 0)
            bytes += words.flatMap { GPURequests.bytes($0) }
        default:
            for _ in 0..<(structure - GPURequest.Header.size) / 4 {
                bytes += GPURequests.bytes(field())
            }
        }
        // Now and then a structure a byte short.
        return input.choice(16) == 0 ? Array(bytes.dropLast()) : bytes
    }

    // Commands that make and let go of what vrend holds: objects, shaders, streamout bindings, sub-contexts.
    static func stream(_ input: inout FuzzInput) -> [UInt32] {
        var words: [UInt32] = []
        for _ in 0..<input.choice(8) {
            let handle = UInt32(input.choice(6))
            switch input.choice(6) {
            case 0:
                words += VirglStream.command(1, UInt32(input.choice(12)), [handle] + Array(repeating: 0, count: 2))
            case 1:
                words += VirglStream.command(3, 0, [handle])
            case 2:
                let length = input.flag() ? UInt32(input.choice(64)) : values[input.choice(values.count)]
                let text = [UInt32](repeating: 0x2020_2020, count: input.choice(8))
                words += VirglStream.command(1, 4, [handle, UInt32(input.choice(7)), length, 8, 0] + text)
            case 3:
                words += VirglStream.command(25, 0, [0] + (0..<input.choice(4)).map { _ in UInt32(input.choice(6)) })
            case 4:
                words += VirglStream.command(UInt32(28 + input.choice(3)), 0, [UInt32(input.choice(4))])
            default:
                words.append(input.integer(UInt32.self))
            }
        }
        return words
    }

    // What came back, in order.
    final class DeliveryLog: @unchecked Sendable {
        // Used on the one thread the target runs on.
        private var lastFenced = 0

        func take(_ number: Int, _ header: GPURequest.Header, _ isFenced: Bool, _ reply: Data) {
            precondition(reply.count >= GPURequest.Header.size, "virtio-gpu-virgl: a reply shorter than a header")
            let replied = GPURequest.Header(reply)
            if replied.isFenced {
                precondition(
                    isFenced && replied.fence == header.fence, "virtio-gpu-virgl: a reply claimed another fence")
            }
            guard isFenced else { return }
            precondition(number > lastFenced, "virtio-gpu-virgl: fenced replies out of order")
            lastFenced = number
        }
    }

    static var seeds: [FuzzSeed] {
        func structured(
            _ program: inout FuzzProgram, _ type: UInt32, fenced: Bool = false, ring: Int? = nil, context: Int = 1,
            _ body: (inout FuzzProgram) -> Void
        ) {
            program.choice(Operation.request.rawValue, of: Operation.allCases.count)
            program.choice(1, of: 4)
            program.flag(true)
            program.flag(true)
            program.choice(types.firstIndex(of: type) ?? 0, of: types.count)
            program.flag(fenced)
            program.integer(UInt16(fenced ? 7 : 0))
            if let ring {
                program.choice(0, of: 8)
                program.choice(ring, of: 66)
            } else {
                program.choice(1, of: 8)
            }
            program.choice(context, of: 4)
            body(&program)
            program.choice(1, of: 16)
        }
        func value(_ program: inout FuzzProgram, _ value: UInt32) {
            if let index = values.firstIndex(of: value) {
                program.choice(1, of: 3)
                program.choice(index, of: values.count)
            } else {
                program.choice(2, of: 3)
                program.integer(value)
            }
        }
        func fields(_ program: inout FuzzProgram, _ list: [UInt32]) {
            for entry in list { value(&program, entry) }
        }

        // Linux's console, then a context that draws behind fences signalled out of order, and a reset.
        var desktop = FuzzProgram()
        structured(&desktop, 0x0100) { _ in }
        structured(&desktop, 0x0101) { fields(&$0, [1, 2, 64, 32]) }
        structured(&desktop, 0x0106) { program in
            program.choice(1, of: 6)
            value(&program, 1)
            program.flag(true)
            program.flag(true)
            program.integer(UInt16(0))
            program.choice(2, of: lengths.count)
        }
        structured(&desktop, 0x0103) { fields(&$0, [0, 0, 64, 32, 0, 1]) }
        structured(&desktop, 0x0105) { fields(&$0, [0, 0, 64, 32, 0, 0, 1, 0]) }
        structured(&desktop, 0x0104) { fields(&$0, [0, 0, 64, 32, 1, 0]) }
        structured(&desktop, 0x0108) { fields(&$0, [1, 0]) }
        structured(&desktop, 0x0200) { program in
            program.bytes(Array("kmscube".utf8))
            program.flag(true)
            program.flag(true)
        }
        structured(&desktop, 0x0204) { fields(&$0, [2, 2, 1, 2, 64, 32, 1, 1, 0, 0, 0, 0]) }
        structured(&desktop, 0x0202) { fields(&$0, [2, 0]) }
        for _ in 0..<3 {
            structured(&desktop, 0x0207, fenced: true) { program in
                program.choice(2, of: 16)
                program.integer(UInt32(0x0001_0007))
                program.integer(UInt32(1))
                program.flag(true)
            }
        }
        desktop.choice(Operation.signal.rawValue, of: Operation.allCases.count)
        desktop.choice(1, of: 3)
        desktop.choice(Operation.signal.rawValue, of: Operation.allCases.count)
        desktop.choice(0, of: 1)
        desktop.choice(Operation.reset.rawValue, of: Operation.allCases.count)

        // A VIRGL2 context through CONTEXT_INIT, a host blob mapped once the region answers, a map off the Mac's pages,
        // a fence on ring 0, an unmap and a reset.
        var blobs = FuzzProgram()
        structured(&blobs, 0x0200) { program in
            program.bytes(Array("venus".utf8))
            program.flag(true)
            program.flag(false)
            program.choice(0, of: 3)
            program.choice(2, of: 5)
        }
        structured(&blobs, 0x010C) { program in
            program.choice(0, of: 4)
            program.flag(true)
            program.choice(1, of: 5)
            value(&program, 2)
            program.choice(2, of: 5)
            program.choice(1, of: 9)
            program.flag(true)
            program.choice(1, of: 4)
        }
        for page4K in [false, true] {
            structured(&blobs, 0x0208) { program in
                program.flag(!page4K)
                program.choice(page4K ? 1 : 0, of: page4K ? 64 : 18)
                value(&program, 2)
                program.flag(true)
            }
        }
        blobs.choice(Operation.poll.rawValue, of: Operation.allCases.count)
        blobs.choice(2, of: 3)
        blobs.choice(1, of: 4)
        structured(&blobs, 0x0207, fenced: true, ring: 0) { program in
            program.flag(false)
            program.choice(1, of: 16)
            program.integer(UInt32(0))
            program.flag(true)
        }
        structured(&blobs, 0x0209) { fields(&$0, [2, 0]) }
        blobs.choice(Operation.poll.rawValue, of: Operation.allCases.count)
        blobs.choice(2, of: 3)
        blobs.choice(1, of: 4)
        blobs.choice(Operation.reset.rawValue, of: Operation.allCases.count)

        var refused = FuzzProgram()
        refused.choice(Operation.request.rawValue, of: Operation.allCases.count)
        refused.choice(1, of: 4)
        refused.flag(false)
        refused.bytes(
            GPURequests.words(0x0106, 1) + GPURequests.bytes(UInt64(3)) + GPURequests.words(0, 0, 1, 0xFFFF_FFFF))
        return [FuzzSeed("desktop", desktop.bytes), FuzzSeed("blobs", blobs.bytes), FuzzSeed("refused", refused.bytes)]
    }
}
