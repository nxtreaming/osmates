import Foundation

// VIRTIO 1.3, 5.3, whose section numbers these are: port 0 alone, with none of the device's features, which Linux
// names hvc0. Set-up scripts, installers' gettys and console sign-ins use it as on Virtualization.framework; the kernel's
// own console stays the PL011 (ADR-0223).
final class VirtioConsole: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    static let queueSize: UInt16 = 128
    // As the PL011's: nothing sends megabytes of it.
    static let inputLimit = 1 << 20
    // Linux writes a page or less at a time; a longer chain's rest is dropped, not copied.
    static let largestWrite = 64 << 10

    enum Queue {
        static let receive = 0
        static let transmit = 1
    }

    // On the vCPU thread that notified, with `deviceLock` held: Linux's hvc console spins until each write comes back.
    private let output: @Sendable (UnsafeRawBufferPointer) -> Void
    private var receiveBuffers: [Virtqueue.Chain] = []
    // What the host sent and no receive buffer has taken yet.
    private var input: [UInt8] = []

    init(
        memory: GuestMemory, powerManaged: Bool = false, output: @escaping @Sendable (UnsafeRawBufferPointer) -> Void,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.output = output
        super.init(
            memory: memory, deviceType: 3, classCode: 0x07_8000, features: 0,
            queueSizes: [Self.queueSize, Self.queueSize], powerManaged: powerManaged, interruptLine: interruptLine,
            sendMessage: sendMessage)
    }

    // Takes what fits under the limit; the driver gets it as it posts receive buffers.
    func receive(_ bytes: Data) {
        deviceLock.withLock {
            input.append(contentsOf: bytes.prefix(max(0, Self.inputLimit - input.count)))
            deliver()
        }
    }

    // MARK: - Queues

    override func process(queue index: Int) {
        switch index {
        case Queue.transmit: transmit()
        case Queue.receive: takeReceiveBuffers()
        default: break
        }
    }

    override func driverReady() {
        takeReceiveBuffers()
        transmit()
    }

    override func resetDeviceSpecific() {
        receiveBuffers = []
        input = []
    }

    private func transmit() {
        guard isDriverReady, !isQuiesced else { return }
        let sent: [Virtqueue.Chain]
        do {
            sent = try queues[Queue.transmit].takeAvailable(from: memory)
        } catch {
            needsReset()
            return
        }
        for chain in sent {
            let bytes = Virtqueue.read(chain, from: memory, limit: Self.largestWrite)
            if !bytes.isEmpty {
                bytes.withUnsafeBytes { output($0) }
            }
        }
        complete(sent.map { (chain: $0, written: 0) }, on: Queue.transmit)
    }

    private func takeReceiveBuffers() {
        guard isDriverReady, !isQuiesced else { return }
        do {
            receiveBuffers += try queues[Queue.receive].takeAvailable(from: memory)
        } catch {
            needsReset()
            return
        }
        deliver()
    }

    // With `deviceLock` held.
    private func deliver() {
        guard isDriverReady, !isQuiesced else { return }
        var delivered: [(chain: Virtqueue.Chain, written: Int)] = []
        while !input.isEmpty, let chain = receiveBuffers.first {
            receiveBuffers.removeFirst()
            let count = min(input.count, chain.writableLength)
            let written = Virtqueue.write(Data(input.prefix(count)), into: chain, of: memory)
            input.removeFirst(written)
            delivered.append((chain: chain, written: written))
        }
        complete(delivered, on: Queue.receive)
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var receiveHeads: [UInt16]
        var input: [UInt8]
    }

    func quiesce() {
        quiesceTransport()
    }

    func resume() {
        resumeTransport()
        deviceLock.withLock {
            transmit()
            takeReceiveBuffers()
        }
    }

    func capture() -> DeviceState {
        deviceLock.withLock {
            .console(
                SavedState(transport: capturedTransport(), receiveHeads: receiveBuffers.map(\.head), input: input))
        }
    }

    func restore(_ saved: DeviceState) throws {
        let name = "the virtio console"
        guard case .console(let saved) = saved else { throw DeviceState.mismatch(name, saved) }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: name)
            guard saved.receiveHeads.count <= Int(queues[Queue.receive].size), saved.input.count <= Self.inputLimit
            else { throw DeviceState.invalid(name, "holds more buffers than its queue or too much input") }
            do {
                receiveBuffers = try saved.receiveHeads.map {
                    try queues[Queue.receive].heldChain(from: $0, in: memory)
                }
            } catch {
                throw DeviceState.invalid(name, "holds a buffer its ring does not describe")
            }
            input = saved.input
        }
    }
}
