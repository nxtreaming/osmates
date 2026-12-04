import Darwin
import Foundation

// VIRTIO 1.3, 5.4, whose section numbers these are: the request queue's buffers filled with the Mac's random bytes, as
// Virtualization.framework's entropy device fills a Linux guest's. The firmware's VirtioRngDxe gives EFI_RNG_PROTOCOL
// from it, which the kernel's EFI stub seeds its random pool and KASLR with; without it the pool waits a second or
// more for jitter entropy at every start, and services that read random numbers wait with it (ADR-0227).
final class VirtioEntropy: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    static let queueSize: UInt16 = 64
    // Linux and the firmware ask for a few dozen bytes at a time; a larger buffer gets this much (5.4.6.1 allows less).
    static let largestRequest = 64 << 10

    enum Queue {
        static let request = 0
    }

    init(
        memory: GuestMemory, powerManaged: Bool = false, interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        // QEMU's virtio-rng-pci class, a device of no other class.
        super.init(
            memory: memory, deviceType: 4, classCode: 0xFF_0000, features: 0, queueSizes: [Self.queueSize],
            powerManaged: powerManaged, interruptLine: interruptLine, sendMessage: sendMessage)
    }

    override func process(queue index: Int) {
        if index == Queue.request { fill() }
    }

    override func driverReady() {
        fill()
    }

    // Each request is filled as it comes, so the device holds none.
    private func fill() {
        guard isDriverReady, !isQuiesced else { return }
        let requests: [Virtqueue.Chain]
        do {
            requests = try queues[Queue.request].takeAvailable(from: memory)
        } catch {
            needsReset()
            return
        }
        var random = [UInt8](repeating: 0, count: Self.largestRequest)
        let filled = requests.map { chain in
            let count = min(chain.writableLength, Self.largestRequest)
            random.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
            let written = random.withUnsafeBytes {
                Virtqueue.write(UnsafeRawBufferPointer(rebasing: $0[..<count]), into: chain, at: 0, of: memory)
            }
            return (chain: chain, written: written)
        }
        complete(filled, on: Queue.request)
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
    }

    func quiesce() {
        quiesceTransport()
    }

    func resume() {
        resumeTransport()
        deviceLock.withLock { fill() }
    }

    func capture() -> DeviceState {
        deviceLock.withLock { .entropy(SavedState(transport: capturedTransport())) }
    }

    func restore(_ saved: DeviceState) throws {
        let name = "the virtio entropy device"
        guard case .entropy(let saved) = saved else { throw DeviceState.mismatch(name, saved) }
        try deviceLock.withLock { try restoreTransport(saved.transport, device: name) }
    }
}
