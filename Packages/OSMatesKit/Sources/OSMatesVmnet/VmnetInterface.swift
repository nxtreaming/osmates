import Foundation
import Synchronization
import vmnet

// An interface on a vmnet network that carries Ethernet frames for a network device OSMates emulates (ADR-0042). The
// machine keeps its own MAC address: vmnet allocates none, and its switch learns the one the frames come from.
// Checksum offload has vmnet verify the checksums of what it delivers and compute those of what it is given; TCP
// segmentation offload lets it coalesce what the host sends into frames of up to 64 KiB.
public final class VmnetInterface: @unchecked Sendable {
    // `reference` is set once in `init` and released once, in `stop`; `calls` and `stopped`, under `condition`, keep
    // `stop` from releasing it while a read or a write uses it.
    public let maximumFrameSize: Int
    private let reference: interface_ref
    private let network: VmnetNetwork
    // vmnet calls back on it when frames arrive, which a guest waits for (ADR-0070).
    private let queue = DispatchQueue(label: "com.osmates.vmnet.interface", qos: .userInitiated)
    private let readLimit: Int
    private let writeLimit: Int
    private let condition = NSCondition()
    private var calls = 0
    private var stopped = false

    public init(network: VmnetNetwork) throws {
        self.network = network
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
        xpc_dictionary_set_bool(description, vmnet_enable_checksum_offload_key, true)
        xpc_dictionary_set_bool(description, vmnet_enable_tso_key, true)
        let started = DispatchSemaphore(value: 0)
        let result = Mutex(Started())
        let reference = vmnet_interface_start_with_network(network.reference, description, queue) {
            status, parameters in
            result.withLock { result in
                result.status = status
                guard let parameters else { return }
                result.frameSize = Int(xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key))
                result.readLimit = Int(xpc_dictionary_get_uint64(parameters, vmnet_read_max_packets_key))
                result.writeLimit = Int(xpc_dictionary_get_uint64(parameters, vmnet_write_max_packets_key))
            }
            started.signal()
        }
        guard let reference else { throw VmnetError(operation: .startInterface, status: .VMNET_FAILURE) }
        started.wait()
        let parameters = result.withLock { $0 }
        guard parameters.status == .VMNET_SUCCESS, parameters.frameSize > 0 else {
            throw VmnetError(operation: .startInterface, status: parameters.status)
        }
        self.reference = reference
        maximumFrameSize = parameters.frameSize
        readLimit = max(parameters.readLimit, 1)
        writeLimit = max(parameters.writeLimit, 1)
    }

    // What the interface's start gives.
    private struct Started {
        var status = vmnet_return_t.VMNET_FAILURE
        var frameSize = 0
        var readLimit = 0
        var writeLimit = 0
    }

    deinit {
        stop()
    }

    // Calls `handler` on the interface's queue until `stop` or the next call, nil for none. vmnet calls it again and
    // again while frames wait unread.
    public func onReadable(_ handler: (@Sendable () -> Void)?) {
        guard enter() else { return }
        defer { leave() }
        guard let handler else {
            vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
            return
        }
        vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) { _, _ in handler() }
    }

    // Sends frames to the network; vmnet takes all of a batch or none, and a frame it refuses is lost, as on a wire.
    public func write(_ frames: [UnsafeRawBufferPointer]) {
        guard enter() else { return }
        defer { leave() }
        var remaining = frames[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(writeLimit)
            remaining = remaining.dropFirst(batch.count)
            Self.withPackets(batch.map { UnsafeMutableRawBufferPointer(mutating: $0) }) { packets, count in
                _ = vmnet_write(reference, packets, &count)
            }
        }
    }

    // Fills `buffers`, each of `maximumFrameSize` bytes, with frames that wait, one a buffer; returns their lengths.
    public func read(into buffers: [UnsafeMutableRawBufferPointer]) -> [Int] {
        guard enter() else { return [] }
        defer { leave() }
        return Self.withPackets(Array(buffers.prefix(readLimit))) { packets, count in
            guard vmnet_read(reference, packets, &count) == .VMNET_SUCCESS else { return [] }
            return (0..<Int(count)).map { packets[$0].vm_pkt_size }
        }
    }

    public func stop() {
        let wasStopped = condition.withLock {
            let wasStopped = stopped
            stopped = true
            while calls > 0 { condition.wait() }
            return wasStopped
        }
        guard !wasStopped else { return }
        vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
        let done = DispatchSemaphore(value: 0)
        if vmnet_stop_interface(reference, queue, { _ in done.signal() }) == .VMNET_SUCCESS {
            done.wait()
        }
    }

    private func enter() -> Bool {
        condition.withLock {
            guard !stopped else { return false }
            calls += 1
            return true
        }
    }

    private func leave() {
        condition.withLock {
            calls -= 1
            if calls == 0 { condition.broadcast() }
        }
    }

    // Describes `buffers` to vmnet as packets of one buffer each, for the time of `body`.
    private static func withPackets<Result>(
        _ buffers: [UnsafeMutableRawBufferPointer], _ body: (UnsafeMutablePointer<vmpktdesc>, inout Int32) -> Result
    ) -> Result {
        let vectors = UnsafeMutablePointer<iovec>.allocate(capacity: max(buffers.count, 1))
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: max(buffers.count, 1))
        defer {
            vectors.deallocate()
            packets.deallocate()
        }
        for (index, buffer) in buffers.enumerated() {
            vectors[index] = iovec(iov_base: buffer.baseAddress, iov_len: buffer.count)
            packets[index] = vmpktdesc(
                vm_pkt_size: buffer.count, vm_pkt_iov: vectors + index, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var count = Int32(buffers.count)
        return body(packets, &count)
    }
}
