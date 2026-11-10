import Foundation
import OSMatesGPU
import Virtualization
import os

// What the GPU's transport needs of a queue element: a VZVirtioQueueElement, or a test's.
protocol GPUQueueElement: AnyObject {
    var readableCount: Int { get }
    func read(count: Int) throws -> Data
    var writableCount: Int { get }
    func write(_ data: Data) throws
    // Exactly once.
    func giveBack()
}

extension VZVirtioQueueElement: GPUQueueElement {
    var readableCount: Int { Int(readBuffersByteCount) }
    var writableCount: Int { Int(writeBuffersAvailableByteCount) }

    func read(count: Int) throws -> Data {
        try readBytes(withExactLength: count)
    }

    func giveBack() {
        returnToQueue()
    }
}

// Requests are copied out of guest memory before decoding; a reply after a reset or a stop has no queue left.
final class GPUTransport: @unchecked Sendable {
    // `generation` is used on `queue` alone, which the framework calls the device's delegate on.
    let queue: DispatchQueue
    let gpu: VirglGPU
    private var generation = 0

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    init(gpu: VirglGPU, queue: DispatchQueue) {
        self.gpu = gpu
        self.queue = queue
    }

    // On `queue`; `map` maps guest memory, nil outside RAM.
    func receive(
        _ element: any GPUQueueElement, from index: Int, map: (_ address: UInt64, _ length: Int) -> GPUMemoryRegion?
    ) {
        let readable = element.readableCount
        guard let source = GPUQueue(rawValue: index), readable >= GPURequest.Header.size,
            readable <= gpu.requestLimit
        else {
            // No fence of the guest's is claimed: its header was not read.
            return finish(element, GPUReply.header(GPUResponse.unspecified, for: GPURequest.Header(type: 0)))
        }
        let bytes: Data
        do {
            bytes = try element.read(count: readable)
        } catch {
            Self.logger.error("The GPU could not read a request: \(error, privacy: .public)")
            return finish(element, GPUReply.header(GPUResponse.unspecified, for: GPURequest.Header(type: 0)))
        }
        let reply = replying(to: element)
        let request: GPURequest
        do {
            request = try GPURequest(bytes)
        } catch {
            let response = (error as? GPURequestError)?.response ?? GPUResponse.unspecified
            return gpu.refuse(GPURequest.Header(bytes), with: response, reply: reply)
        }
        var backing: [GPUMemoryRegion]?
        switch request.command {
        case .attachBacking(_, let entries), .resourceCreateBlob(_, let entries):
            backing = GPUMemoryRegion.map(entries, with: map)
        default:
            break
        }
        gpu.execute(request, on: source, backing: backing, reply: reply)
    }

    private func replying(to element: any GPUQueueElement) -> @Sendable (Data) -> Void {
        let held = HeldElement(element)
        let generation = generation
        return { [weak self] reply in
            self?.queue.async { [weak self] in
                guard let self, generation == self.generation else { return }
                finish(held.element, reply)
            }
        }
    }

    // As much of the reply as the driver gave room for.
    private func finish(_ element: any GPUQueueElement, _ reply: Data) {
        let room = element.writableCount
        if room > 0 {
            do {
                try element.write(reply.prefix(room))
            } catch {
                Self.logger.error("The GPU could not write a reply: \(error, privacy: .public)")
            }
        }
        element.giveBack()
    }

    // On `queue`: the device and the renderer let go of everything the guest gave them.
    func reset() {
        generation += 1
        gpu.reset()
    }

    func stop() {
        generation += 1
        gpu.stop()
    }
}

// An element on its way to the renderer's thread and back; only `queue` touches it.
private final class HeldElement: @unchecked Sendable {
    let element: any GPUQueueElement

    init(_ element: any GPUQueueElement) {
        self.element = element
    }
}
