import Foundation
import Synchronization
import vmnet

// An interface on a vmnet network that carries Ethernet frames for a network device OSMates emulates (ADR-0042). The
// machine keeps its own MAC address: vmnet allocates none, and its switch learns the one the frames come from.
// Checksum offload has vmnet verify the checksums of what it delivers and compute those of what it is given; TCP
// segmentation offload lets it coalesce what the host sends into frames of up to 64 KiB.
public final class VmnetInterface: @unchecked Sendable {
    // The engine's device takes checksum offload and TSO; the file handle's relay takes none, so frames are at most
    // 1514 bytes (ADR-0086).
    public enum Offloads: Sendable {
        case checksumAndSegmentation
        case none
    }

    // `reference` is set once in `init` and released once, in `stop`; `inFlight` and `stopped`, under `condition`,
    // keep `stop` from releasing it while a read or a write uses it.
    public let maximumFrameSize: Int
    private let reference: interface_ref
    private let network: VmnetNetwork
    private let functions: VmnetInterfaceFunctions
    // vmnet calls back on it when frames arrive, which a guest waits for (ADR-0070).
    private let queue: DispatchQueue
    private let calls: VmnetCalls
    private let readLimit: Int
    private let writeLimit: Int
    private let condition = NSCondition()
    private var inFlight = 0
    private var stopped = false

    private init(
        reference: interface_ref, network: VmnetNetwork, queue: DispatchQueue, calls: VmnetCalls,
        functions: VmnetInterfaceFunctions, started: Started
    ) {
        self.reference = reference
        self.network = network
        self.queue = queue
        self.calls = calls
        self.functions = functions
        maximumFrameSize = started.frameSize
        readLimit = max(started.readLimit, 1)
        writeLimit = max(started.writeLimit, 1)
    }

    // Through `VmnetCalls`, which bounds the wait for the start block. The block can run before the start returns the
    // handle, so whichever comes second answers.
    static func start(
        on network: VmnetNetwork, offloads: Offloads, calls: VmnetCalls, functions: VmnetInterfaceFunctions,
        answer: @escaping @Sendable (Result<VmnetInterface, VmnetError>) -> Void
    ) {
        let queue = DispatchQueue(label: "com.osmates.vmnet.interface", qos: .userInitiated)
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, false)
        xpc_dictionary_set_bool(description, vmnet_enable_checksum_offload_key, offloads == .checksumAndSegmentation)
        xpc_dictionary_set_bool(description, vmnet_enable_tso_key, offloads == .checksumAndSegmentation)
        let pending = Pending()
        let finish = { @Sendable (change: (inout PendingStart) -> Void) in
            let ready = pending.state.withLock { pending -> (InterfaceReference, Started)? in
                change(&pending)
                guard let reference = pending.reference, let started = pending.started else { return nil }
                return (reference, started)
            }
            guard let (reference, started) = ready else { return }
            guard started.status == .VMNET_SUCCESS, started.frameSize > 0 else {
                return answer(.failure(VmnetError(operation: .startInterface, status: started.status)))
            }
            answer(
                .success(
                    VmnetInterface(
                        reference: reference.reference, network: network, queue: queue, calls: calls,
                        functions: functions, started: started)
                ))
        }
        let reference = functions.start(network.reference, description, queue) { status, parameters in
            var started = Started(status: status)
            if let parameters {
                started.frameSize = Int(xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key))
                started.readLimit = Int(xpc_dictionary_get_uint64(parameters, vmnet_read_max_packets_key))
                started.writeLimit = Int(xpc_dictionary_get_uint64(parameters, vmnet_write_max_packets_key))
            }
            finish { $0.started = started }
        }
        guard let reference else {
            return answer(.failure(VmnetError(operation: .startInterface, status: .VMNET_FAILURE)))
        }
        finish { $0.reference = InterfaceReference(reference: reference) }
    }

    // What the interface's start gives.
    private struct Started {
        var status: vmnet_return_t
        var frameSize = 0
        var readLimit = 0
        var writeLimit = 0
    }

    private struct PendingStart {
        var reference: InterfaceReference?
        var started: Started?
    }

    private final class Pending: Sendable {
        let state = Mutex(PendingStart())
    }

    deinit {
        stop()
    }

    // Calls `handler` on the interface's queue until `stop` or the next call, nil for none. vmnet calls it again and
    // again while frames wait unread.
    public func onReadable(_ handler: (@Sendable () -> Void)?) {
        guard enter() else { return }
        defer { leave() }
        functions.onReadable(reference, handler.map { (queue, $0) })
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
                _ = functions.write(reference, packets, &count)
            }
        }
    }

    // Fills `buffers`, each of `maximumFrameSize` bytes, with frames that wait, one a buffer; returns their lengths.
    public func read(into buffers: [UnsafeMutableRawBufferPointer]) -> [Int] {
        guard enter() else { return [] }
        defer { leave() }
        return Self.withPackets(Array(buffers.prefix(readLimit))) { packets, count in
            guard functions.read(reference, packets, &count) == .VMNET_SUCCESS else { return [] }
            return (0..<Int(count)).map { packets[$0].vm_pkt_size }
        }
    }

    // Waits for the reads and writes in flight, then hands vmnet's stop to `VmnetCalls` and returns.
    public func stop() {
        let wasStopped = condition.withLock {
            let wasStopped = stopped
            stopped = true
            while inFlight > 0 { condition.wait() }
            return wasStopped
        }
        guard !wasStopped else { return }
        functions.onReadable(reference, nil)
        let (handle, queue, functions) = (InterfaceReference(reference: reference), self.queue, self.functions)
        calls.stop(keeping: network) { answer in
            let status = functions.stop(handle.reference, queue) { _ in answer(.success(())) }
            if status != .VMNET_SUCCESS {
                answer(.failure(VmnetError(operation: .stopInterface, status: status)))
            }
        }
    }

    private func enter() -> Bool {
        condition.withLock {
            guard !stopped else { return false }
            inFlight += 1
            return true
        }
    }

    private func leave() {
        condition.withLock {
            inFlight -= 1
            if inFlight == 0 { condition.broadcast() }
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

// vmnet's interface calls; unit tests, which vmnet makes no interface for, put stand-ins in their place.
struct VmnetInterfaceFunctions: Sendable {
    var start:
        @Sendable (
            vmnet_network_ref, xpc_object_t, DispatchQueue,
            @escaping @Sendable (vmnet_return_t, xpc_object_t?) -> Void
        ) -> interface_ref?
    var onReadable: @Sendable (interface_ref, (DispatchQueue, @Sendable () -> Void)?) -> Void
    var read: @Sendable (interface_ref, UnsafeMutablePointer<vmpktdesc>, UnsafeMutablePointer<Int32>) -> vmnet_return_t
    var write: @Sendable (interface_ref, UnsafeMutablePointer<vmpktdesc>, UnsafeMutablePointer<Int32>) -> vmnet_return_t
    var stop: @Sendable (interface_ref, DispatchQueue, @escaping @Sendable (vmnet_return_t) -> Void) -> vmnet_return_t

    static let vmnet = VmnetInterfaceFunctions(
        start: { network, description, queue, started in
            vmnet_interface_start_with_network(network, description, queue) { status, parameters in
                started(status, parameters)
            }
        },
        onReadable: { reference, readable in
            guard let readable else {
                vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
                return
            }
            let handler = readable.1
            vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, readable.0) { _, _ in
                handler()
            }
        },
        read: { vmnet_read($0, $1, $2) },
        write: { vmnet_write($0, $1, $2) },
        stop: { reference, queue, stopped in
            vmnet_stop_interface(reference, queue) { status in stopped(status) }
        })
}
