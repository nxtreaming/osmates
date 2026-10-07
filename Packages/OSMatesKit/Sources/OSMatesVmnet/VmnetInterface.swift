import Foundation
import Synchronization
import vmnet

// An interface on a vmnet network that carries Ethernet frames for a machine whose network device OSMates
// emulates (ADR-0026). The machine keeps its own MAC address: vmnet allocates none, and its switch learns the
// one the frames come from.
public final class VmnetInterface: @unchecked Sendable {
    // `reference` is set once in `init` and released once, in `stop`; `stopped` guards that.
    public let maximumFrameSize: Int
    private let reference: interface_ref
    private let network: VmnetNetwork
    private let queue = DispatchQueue(label: "com.osmates.vmnet.interface")
    private let stopped = Mutex(false)
    // Frames in one call of vmnet_read or vmnet_write.
    private static let batch = 64

    public init(network: VmnetNetwork) throws {
        self.network = network
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
        let started = DispatchSemaphore(value: 0)
        let result = Mutex<(status: vmnet_return_t, frameSize: Int)>((.VMNET_FAILURE, 0))
        let reference = vmnet_interface_start_with_network(network.reference, description, queue) {
            status, parameters in
            let frameSize = parameters.map { Int(xpc_dictionary_get_uint64($0, vmnet_max_packet_size_key)) } ?? 0
            result.withLock { $0 = (status, frameSize) }
            started.signal()
        }
        guard let reference else { throw VmnetError(operation: .startInterface, status: .VMNET_FAILURE) }
        started.wait()
        let (status, frameSize) = result.withLock { $0 }
        guard status == .VMNET_SUCCESS, frameSize > 0 else {
            throw VmnetError(operation: .startInterface, status: status)
        }
        self.reference = reference
        maximumFrameSize = frameSize
    }

    deinit {
        stop()
    }

    // Calls `handler` on the interface's queue with the frames that arrive, until `stop`.
    public func receive(_ handler: @escaping @Sendable ([Data]) -> Void) {
        vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) { [weak self] _, _ in
            while let self, let frames = self.read(), !frames.isEmpty {
                handler(frames)
            }
        }
    }

    // Sends frames to the network; vmnet takes all of a batch or none, and a frame it refuses is lost, as on a wire.
    public func send(_ frames: [Data]) {
        var remaining = frames[...]
        while !remaining.isEmpty {
            let part = remaining.prefix(Self.batch)
            remaining = remaining.dropFirst(part.count)
            Self.withPackets(part.map { Data($0) }) { packets, count in
                _ = vmnet_write(reference, packets, &count)
            }
        }
    }

    public func stop() {
        let wasStopped = stopped.withLock { stopped in
            defer { stopped = true }
            return stopped
        }
        guard !wasStopped else { return }
        vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
        let done = DispatchSemaphore(value: 0)
        if vmnet_stop_interface(reference, DispatchQueue.global(), { _ in done.signal() }) == .VMNET_SUCCESS {
            done.wait()
        }
    }

    // The frames that wait, a batch at most; nil when vmnet cannot be read.
    private func read() -> [Data]? {
        let buffers = [Data](repeating: Data(count: maximumFrameSize), count: Self.batch)
        return Self.withPackets(buffers) { packets, count in
            guard vmnet_read(reference, packets, &count) == .VMNET_SUCCESS else { return nil }
            return (0..<Int(count)).map { index in
                Data(bytes: packets[index].vm_pkt_iov.pointee.iov_base, count: packets[index].vm_pkt_size)
            }
        }
    }

    // Describes `buffers` to vmnet as packets of one buffer each, for the time of `body`.
    private static func withPackets<Result>(
        _ buffers: [Data], _ body: (UnsafeMutablePointer<vmpktdesc>, inout Int32) -> Result
    ) -> Result {
        let storage = buffers.map { buffer -> UnsafeMutableRawBufferPointer in
            let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: max(buffer.count, 1), alignment: 16)
            buffer.copyBytes(to: copy)
            return copy
        }
        let vectors = UnsafeMutablePointer<iovec>.allocate(capacity: max(storage.count, 1))
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: max(storage.count, 1))
        defer {
            for buffer in storage {
                buffer.deallocate()
            }
            vectors.deallocate()
            packets.deallocate()
        }
        for (index, buffer) in storage.enumerated() {
            vectors[index] = iovec(iov_base: buffer.baseAddress, iov_len: buffers[index].count)
            packets[index] = vmpktdesc(
                vm_pkt_size: buffers[index].count, vm_pkt_iov: vectors + index, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var count = Int32(storage.count)
        return body(packets, &count)
    }
}
