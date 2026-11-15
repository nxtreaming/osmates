import Foundation
import OSMatesDomain
import Synchronization

// A virtio file system device (VIRTIO 1.3, 5.11, whose section numbers these are) with the tag `osmates`, a
// high-priority queue and one request queue, whose FUSE requests the composition root's file server answers
// (ADR-0043). A doorbell only schedules the work, which runs on a queue of the device's own: it copies each request
// into host memory with `deviceLock` held, has the server answer it without the lock, and writes the reply back with
// the lock, unless the driver reset the device meanwhile.
final class VirtioFileSystem: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    // `scheduled` guards itself; the buffers and `endedResets` belong to `work`.

    // The request queue takes a request of 256 pages without indirect descriptors.
    static let queueSizes: [UInt16] = [256, 1024]
    private static let tagLength = 36

    private let server: HypervisorEngine.FileServer
    private let work = DispatchQueue(label: "com.osmates.hypervisor.virtio-fs")
    private let scheduled = Mutex(false)
    private let request: UnsafeMutableRawBufferPointer
    private let reply: UnsafeMutableRawBufferPointer
    // The resets the server's session ended for.
    private var endedResets = 0

    init(
        memory: GuestMemory, server: HypervisorEngine.FileServer, powerManaged: Bool = false,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.server = server
        request = .allocate(byteCount: server.maximumRequest, alignment: 16)
        reply = .allocate(byteCount: server.maximumReply, alignment: 16)
        super.init(
            memory: memory, deviceType: 26, classCode: 0x01_8000, features: 0, queueSizes: Self.queueSizes,
            powerManaged: powerManaged, interruptLine: interruptLine, sendMessage: sendMessage)
    }

    deinit {
        request.deallocate()
        reply.deallocate()
    }

    // MARK: - Configuration (5.11.4)

    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        // The tag, padded with NUL, then num_request_queues.
        let tag = Array(SharedFolder.tag.utf8.prefix(Self.tagLength))
        let bytes = tag + [UInt8](repeating: 0, count: Self.tagLength - tag.count) + AML.bytes(UInt32(1))
        return Self.read(bytes, at: offset, width: width)
    }

    override func process(queue index: Int) {
        schedule()
    }

    override func driverReady() {
        schedule()
    }

    // With `deviceLock` held: the server's session ends on the device's queue, after the passes that began before,
    // whose replies are dropped, unless a pass that took the driver's next requests ended it first.
    override func resetDeviceSpecific() {
        let resets = resets
        work.async { [weak self] in self?.endSession(through: resets) }
    }

    private func endSession(through resets: Int) {
        guard endedResets < resets else { return }
        endedResets = resets
        server.endSession()
    }

    override func stop() {
        super.stop()
        work.sync {}
        server.endSession()
    }

    // Waits for the passes scheduled so far.
    func drain() {
        work.sync {}
    }

    // MARK: - Saved state (ADR-0064)

    // The transport, and the server's session: the guest's nodes and open files, which a restore opens again.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var session: Data
    }

    // The requests under way get their replies; the next pass waits for `resume`.
    func quiesce() {
        quiesceTransport()
        drain()
    }

    func resume() {
        resumeTransport()
        schedule()
    }

    func capture() throws -> DeviceState {
        let transport = deviceLock.withLock { capturedTransport() }
        return .fileSystem(SavedState(transport: transport, session: try work.sync { try server.saveSession() }))
    }

    func restore(_ saved: DeviceState) throws {
        guard case .fileSystem(let saved) = saved else { throw DeviceState.mismatch("the virtio file system", saved) }
        try deviceLock.withLock { try restoreTransport(saved.transport, device: "the virtio file system") }
        try work.sync {
            endedResets = resets
            try server.restoreSession(saved.session)
        }
    }

    private func schedule() {
        let already = scheduled.withLock { scheduled in
            defer { scheduled = true }
            return scheduled
        }
        if !already { work.async { [weak self] in self?.pass() } }
    }

    // MARK: - Requests (5.11.6)

    private func pass() {
        while true {
            let taken = deviceLock.withLock { () -> (resets: Int, chains: [(Int, Virtqueue.Chain)])? in
                scheduled.withLock { $0 = false }
                guard isDriverReady, !isQuiesced else { return nil }
                var chains: [(Int, Virtqueue.Chain)] = []
                for queue in queues.indices {
                    do {
                        chains += try queues[queue].takeAvailable(from: memory).map { (queue, $0) }
                    } catch {
                        needsReset()
                        return nil
                    }
                }
                return (resets, chains)
            }
            guard let taken, !taken.chains.isEmpty else { return }
            // A pass queued before a reset serves the requests after it: the session ends before them.
            endSession(through: taken.resets)
            for (queue, chain) in taken.chains {
                // The driver may change its buffers after handing them over: only the copy is read.
                let copied = unlessReset(since: taken.resets) {
                    Virtqueue.copy(chain, from: memory, into: request)
                }
                guard let copied else { return }
                let room = UnsafeMutableRawBufferPointer(rebasing: reply[0..<min(chain.writableLength, reply.count)])
                let length = server.handle(UnsafeRawBufferPointer(rebasing: request[0..<copied]), room)
                let completed = unlessReset(since: taken.resets) { () -> Bool in
                    let written = Virtqueue.write(
                        UnsafeRawBufferPointer(rebasing: reply[0..<length]), into: chain, at: 0, of: memory)
                    complete(chain, written: written, on: queue)
                    return true
                }
                guard completed == true else { return }
            }
        }
    }
}
