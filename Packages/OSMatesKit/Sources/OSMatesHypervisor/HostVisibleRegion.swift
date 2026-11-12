import Foundation
import Hypervisor
import OSMatesGPU
import Synchronization
import os

// The accelerated GPU's host-visible region, shared memory region 1 behind its BAR 2 (ADR-0193). Each blob's host memory
// stays at the offset the guest picked, and reaches the guest's addresses through Hypervisor.framework only while the
// BAR decodes whole inside the high PCI window, where nothing else is mapped: a BAR the guest moves takes the mappings
// with it, and one that stops decoding or leaves the window shows none. Offsets, lengths and host memory are whole
// pages of the Mac, mappings overlap none and stay inside the region.
final class HostVisibleRegion: GPUSharedMemory, @unchecked Sendable {
    // Where the region reaches the guest: Hypervisor.framework's address space, or a test's.
    struct AddressSpace: Sendable {
        var map: @Sendable (_ bytes: UnsafeMutableRawPointer, _ address: UInt64, _ length: UInt64) throws -> Void
        var unmap: @Sendable (_ address: UInt64, _ length: UInt64) throws -> Void

        init(
            map:
                @escaping @Sendable (_ bytes: UnsafeMutableRawPointer, _ address: UInt64, _ length: UInt64) throws
                -> Void,
            unmap: @escaping @Sendable (_ address: UInt64, _ length: UInt64) throws -> Void
        ) {
            self.map = map
            self.unmap = unmap
        }

        // Read and write, no execution: the guest's GPU memory holds no code the guest runs from there.
        static let hypervisor = AddressSpace(
            map: { bytes, address, length in
                try check(
                    hv_vm_map(bytes, address, Int(length), hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE)),
                    "hv_vm_map")
            },
            unmap: { address, length in try check(hv_vm_unmap(address, Int(length)), "hv_vm_unmap") })
    }

    enum Refusal: Error, Equatable, CustomStringConvertible {
        case unaligned
        case outside
        case overlaps(offset: UInt64)
        case notMapped(offset: UInt64)
        case hypervisor(String)

        var description: String {
            switch self {
            case .unaligned: "off the Mac's 16 KiB pages"
            case .outside: "past the region's end"
            case .overlaps(let offset): "over the mapping at \(offset)"
            case .notMapped(let offset): "nothing of that length is mapped at \(offset)"
            case .hypervisor(let reason): reason
            }
        }
    }

    // The host memory by its address, which the renderer keeps until the unmap.
    private struct Mapping {
        var host: UInt
        var length: UInt64

        var bytes: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: host) }
    }

    private struct State {
        // Where BAR 2 decodes, when the region may reach the guest there.
        var base: UInt64?
        // By offset.
        var mappings: [UInt64: Mapping] = [:]
    }

    static let page = UInt64(GPUProtocol.blobAlignment)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    let size: UInt64
    let window: Range<UInt64>
    private let space: AddressSpace
    private let state = Mutex(State())

    init(size: UInt64 = GPULimits.hostVisibleSize, window: Range<UInt64>, space: AddressSpace = .hypervisor) {
        precondition(size % Self.page == 0 && window.count >= size)
        self.size = size
        self.window = window
        self.space = space
    }

    // Where the guest sees offset 0 now, nil while it sees none of the region.
    var guestAddress: UInt64? {
        state.withLock { $0.base }
    }

    // The offsets mapped and their lengths.
    var mapped: [UInt64: UInt64] {
        state.withLock { $0.mappings.mapValues(\.length) }
    }

    // `done` comes before this returns.
    func map(
        _ bytes: UnsafeMutableRawPointer, at offset: UInt64, length: UInt64,
        done: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let mapping = Mapping(host: UInt(bitPattern: bytes), length: length)
        let refusal = state.withLock { state -> Refusal? in
            if let refusal = refusal(offset: offset, mapping: mapping, in: state) { return refusal }
            if let base = state.base, let bytes = mapping.bytes {
                do {
                    try space.map(bytes, base + offset, length)
                } catch {
                    return .hypervisor(String(describing: error))
                }
            }
            state.mappings[offset] = mapping
            return nil
        }
        done(refusal)
    }

    // The guest no longer sees the memory once `done` comes, which is before this returns. A refused unmap of what
    // is mapped still forgets it: Hypervisor.framework refuses one only of a machine that is gone.
    func unmap(at offset: UInt64, length: UInt64, done: @escaping @Sendable ((any Error)?) -> Void) {
        let refusal = state.withLock { state -> Refusal? in
            guard let mapping = state.mappings[offset], mapping.length == length else {
                return .notMapped(offset: offset)
            }
            state.mappings[offset] = nil
            guard let base = state.base else { return nil }
            do {
                try space.unmap(base + offset, length)
                return nil
            } catch {
                return .hypervisor(String(describing: error))
            }
        }
        done(refusal)
    }

    // Where BAR 2 decodes now, nil while it does not. A base off the Mac's pages, or a BAR not whole inside the window,
    // shows nothing.
    func place(at address: UInt64?) {
        let base = address.flatMap { address -> UInt64? in
            guard address % Self.page == 0, address >= window.lowerBound, address <= window.upperBound,
                size <= window.upperBound - address
            else { return nil }
            return address
        }
        state.withLock { state in
            guard state.base != base else { return }
            for (offset, mapping) in state.mappings.sorted(by: { $0.key < $1.key }) {
                if let old = state.base {
                    do {
                        try space.unmap(old + offset, mapping.length)
                    } catch {
                        Self.logger.error(
                            "The GPU's host-visible memory at \(offset) did not leave its old place: \(String(describing: error), privacy: .public)"
                        )
                    }
                }
                if let base, let bytes = mapping.bytes {
                    do {
                        try space.map(bytes, base + offset, mapping.length)
                    } catch {
                        Self.logger.error(
                            "The GPU's host-visible memory at \(offset) did not reach its new place: \(String(describing: error), privacy: .public)"
                        )
                    }
                }
            }
            state.base = base
        }
    }

    // Why the mapping cannot go at `offset`; nil when it can.
    private func refusal(offset: UInt64, mapping: Mapping, in state: State) -> Refusal? {
        let length = mapping.length
        guard offset % Self.page == 0, length % Self.page == 0, UInt64(mapping.host) % Self.page == 0,
            mapping.host != 0
        else { return .unaligned }
        guard length > 0, offset <= size, length <= size - offset else { return .outside }
        if let other = state.mappings.first(where: { $0.key < offset + length && offset < $0.key + $0.value.length }) {
            return .overlaps(offset: other.key)
        }
        return nil
    }
}
