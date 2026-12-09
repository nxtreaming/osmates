import Foundation
import Hypervisor
import OSMatesGPU
import Synchronization
import os

// Host memory behind one of the accelerated GPU's BARs (ADR-0193): the host-visible region, shared memory region 1
// behind BAR 2, or for a Windows guest BAR 0's framebuffer before the device's structures. Each mapping's host memory
// stays at the offset it was given, and reaches the guest's addresses through Hypervisor.framework only while the BAR
// decodes whole inside the high PCI window, where nothing else is mapped: a BAR the guest moves takes the mappings with
// it, and one that stops decoding or leaves the window shows none. Offsets, lengths and host memory are whole pages of
// the VM's stage 2, the Mac's 16 KiB or 4 KiB, mappings overlap none and stay inside the region.
// A hole the guest faults on gets a zeroed scratch page, as a real GPU's BAR is memory wherever nothing is mapped.
// So does the BAR's last place while it does not decode, where a PCI bus would drop the access.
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
        case unaligned(page: UInt64)
        case outside
        case overlaps(offset: UInt64)
        case notMapped(offset: UInt64)
        case hypervisor(String)

        var description: String {
            switch self {
            case .unaligned(let page): "off the region's \(page >> 10) KiB pages"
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
        // False while the BAR does not decode, or where Hypervisor.framework refused the map.
        var shown = false

        var bytes: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: host) }
    }

    // The guest runs the access again either way.
    enum Fault: Equatable {
        case scratch(isFirst: Bool)
        // In the BAR's last place while it does not decode.
        case stale(isFirst: Bool)
        // Another vCPU's fault or a blob map got there first.
        case mapped

        // The machine run's first fault that got a scratch page.
        var isFirst: Bool { self == .scratch(isFirst: true) || self == .stale(isFirst: true) }
    }

    // What lets something else take the BAR's last place, after which stale accesses there get no scratch page.
    enum Withdrawal: String {
        case deviceReset = "the device's reset"
        case conventionalReset = "a conventional reset"
        case anotherBAR = "another BAR decoding there"
        case outsideWindow = "the BAR decoding outside the window"
    }

    // Where the BAR decodes, or last did.
    private struct Placement {
        var address: UInt64
        var decodes: Bool
        // When the BAR came there, or stopped decoding there.
        var since: ContinuousClock.Instant
        // Set once stale accesses there get no scratch page.
        var withdrawn: (reason: Withdrawal, at: ContinuousClock.Instant)?
    }

    private struct State {
        // Nil until the BAR first decodes whole inside the window.
        var placement: Placement?
        // Where the placement was before it moved, and when, for the log.
        var previous: (address: UInt64, left: ContinuousClock.Instant)?
        // By offset.
        var mappings: [UInt64: Mapping] = [:]
        // By offset from `scratchBase`.
        var scratch: Set<UInt64> = []
        var scratchFaults = 0
        // Those of `scratchFaults` while the BAR did not decode.
        var staleFaults = 0
        // The last scratch page Hypervisor.framework refused, for the vCPU's line before it stops the machine.
        var refusal: (offset: UInt64, reason: String)?

        var base: UInt64? {
            placement.flatMap { $0.decodes ? $0.address : nil }
        }

        // Where the scratch pages are: the BAR's place, or its last one until that is withdrawn.
        var scratchBase: UInt64? {
            placement.flatMap { $0.decodes || $0.withdrawn == nil ? $0.address : nil }
        }
    }

    // The Mac's page, which the scratch page is one of.
    static let hostPage = UInt64(GPUProtocol.blobAlignment)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    let size: UInt64
    let window: Range<UInt64>
    // The BAR the region is behind, and what the log calls its memory.
    let bar: Int
    let name: String
    // The VM's stage 2 page: the Mac's, or 4 KiB, which a guest driver without BLOB_ALIGNMENT places blobs on.
    let page: UInt64
    private let space: AddressSpace
    private let state = Mutex(State())
    private let scratch: UnsafeMutableRawPointer

    init(
        size: UInt64 = GPULimits.hostVisibleSize, window: Range<UInt64>, page: UInt64 = hostPage, bar: Int = 2,
        name: String = "host-visible memory", space: AddressSpace = .hypervisor
    ) {
        precondition(page.nonzeroBitCount == 1 && page <= Self.hostPage && size % page == 0 && window.count >= size)
        self.size = size
        self.window = window
        self.bar = bar
        self.name = name
        self.page = page
        self.space = space
        scratch = UnsafeMutableRawPointer.allocate(byteCount: Int(Self.hostPage), alignment: Int(Self.hostPage))
        scratch.initializeMemory(as: UInt8.self, repeating: 0, count: Int(Self.hostPage))
    }

    // Hypervisor.framework's VM goes before the machine lets its GPU go.
    deinit {
        scratch.deallocate()
    }

    // Where the guest sees offset 0 now, nil while it sees none of the region.
    var guestAddress: UInt64? {
        state.withLock { $0.base }
    }

    // The offsets mapped and their lengths.
    var mapped: [UInt64: UInt64] {
        state.withLock { $0.mappings.mapValues(\.length) }
    }

    var scratchPages: Set<UInt64> {
        state.withLock { $0.scratch }
    }

    // Since the region was made, across the device's resets.
    var scratchFaults: Int {
        state.withLock { $0.scratchFaults }
    }

    var staleFaults: Int {
        state.withLock { $0.staleFaults }
    }

    // `done` comes before this returns.
    func map(
        _ bytes: UnsafeMutableRawPointer, at offset: UInt64, length: UInt64,
        done: @escaping @Sendable ((any Error)?) -> Void
    ) {
        var mapping = Mapping(host: UInt(bitPattern: bytes), length: length)
        let refusal = state.withLock { state -> Refusal? in
            if let refusal = refusal(offset: offset, mapping: mapping, in: state) { return refusal }
            if let base = state.base, let bytes = mapping.bytes {
                do {
                    for covered in state.scratch.filter({ $0 >= offset && $0 - offset < length }).sorted() {
                        state.scratch.remove(covered)
                        try space.unmap(base + covered, page)
                    }
                    try space.map(bytes, base + offset, length)
                } catch {
                    return .hypervisor(String(describing: error))
                }
                mapping.shown = true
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
            guard let base = state.base, mapping.shown else { return nil }
            do {
                try space.unmap(base + offset, length)
                return nil
            } catch {
                return .hypervisor(String(describing: error))
            }
        }
        done(refusal)
    }

    // Only a place where the BAR stopped decoding: one where it decodes comes back from its PCI function.
    struct SavedPlace: Codable, Equatable, Sendable {
        var address: UInt64
        var withdrawn: String?
    }

    var savedPlace: SavedPlace? {
        state.withLock { state in
            guard let placement = state.placement, !placement.decodes else { return nil }
            return SavedPlace(address: placement.address, withdrawn: placement.withdrawn?.reason.rawValue)
        }
    }

    // Before the guest runs, so that its stale accesses there get scratch pages as before the save.
    func restore(_ saved: SavedPlace) throws {
        let withdrawal = try saved.withdrawn.map { reason in
            guard let withdrawal = Withdrawal(rawValue: reason) else {
                throw DeviceState.invalid("the GPU's \(name)", "was withdrawn for a reason it does not know")
            }
            return withdrawal
        }
        guard saved.address % page == 0, window.contains(saved.address), size <= window.upperBound - saved.address
        else { throw DeviceState.invalid("the GPU's \(name)", "had its BAR outside the high PCI window") }
        state.withLock { state in
            state.placement = Placement(
                address: saved.address, decodes: false, since: .now, withdrawn: withdrawal.map { ($0, .now) })
        }
    }

    // Where the BAR decodes, nil while it does not; off the region's pages or not whole inside the window, it shows nothing.
    func place(at address: UInt64?) {
        let base = address.flatMap { address -> UInt64? in
            guard address % page == 0, address >= window.lowerBound, address <= window.upperBound,
                size <= window.upperBound - address
            else { return nil }
            return address
        }
        state.withLock { state in
            let old = state.base
            if old != base {
                // Stale scratch pages never follow the BAR to its new place.
                moveScratch(to: old == nil ? nil : base, in: &state)
                for (offset, mapping) in state.mappings.sorted(by: { $0.key < $1.key }) {
                    if let old, mapping.shown {
                        do {
                            try space.unmap(old + offset, mapping.length)
                        } catch {
                            Self.logger.error(
                                "The GPU's \(self.name, privacy: .public) at \(offset) did not leave its old place: \(String(describing: error), privacy: .public)"
                            )
                        }
                    }
                    state.mappings[offset]?.shown = false
                    if let base, let bytes = mapping.bytes {
                        do {
                            try space.map(bytes, base + offset, mapping.length)
                            state.mappings[offset]?.shown = true
                        } catch {
                            Self.logger.error(
                                "The GPU's \(self.name, privacy: .public) at \(offset) did not reach its new place: \(String(describing: error), privacy: .public)"
                            )
                        }
                    }
                }
                let place = base ?? old
                if let last = state.placement, last.address != place { state.previous = (last.address, .now) }
                state.placement = place.map { Placement(address: $0, decodes: base != nil, since: .now) }
            }
            // The BAR placed again, though outside the window: its last place is no longer its own.
            if address != nil, base == nil { withdraw(.outsideWindow, in: &state) }
        }
    }

    // Nil leaves the abort to the vCPU's handling of addresses the region does not hold.
    func fault(at address: UInt64) -> Fault? {
        guard window.contains(address) else { return nil }
        return state.withLock { state -> Fault? in
            guard let placement = state.placement, let base = state.scratchBase, address >= base, address - base < size
            else { return nil }
            let offset = (address - base) / page * page
            if state.scratch.contains(offset) { return .mapped }
            // A blob that did not reach the BAR's place gets a scratch page as a hole does.
            if placement.decodes, state.mappings.contains(where: { $0.value.shown && Self.covers($0, offset) }) {
                return .mapped
            }
            do {
                try space.map(scratch, base + offset, page)
            } catch {
                state.refusal = (offset, String(describing: error))
                // Debug only: the guest may repeat the access.
                Self.logger.debug(
                    "The GPU's \(self.name, privacy: .public) at \(offset) did not get its scratch page: \(String(describing: error), privacy: .public)"
                )
                return nil
            }
            state.refusal = nil
            state.scratch.insert(offset)
            state.scratchFaults += 1
            let isFirst = state.scratchFaults == 1
            guard !placement.decodes else { return .scratch(isFirst: isFirst) }
            state.staleFaults += 1
            return .stale(isFirst: isFirst)
        }
    }

    // The device's reset leaves no scratch pages, and, while the BAR does not decode, its last place gets none.
    func dropScratchPages() {
        state.withLock { state in
            moveScratch(to: nil, in: &state)
            withdraw(.deviceReset, in: &state)
        }
    }

    // Something else may take the BAR's last place: stale accesses there get no scratch page until it decodes again.
    func withdraw(_ reason: Withdrawal) {
        state.withLock { withdraw(reason, in: &$0) }
    }

    // Every BAR about to decode on the bus: one over this BAR's last place takes it from stale accesses first.
    func barsWillDecode(_ bars: [(address: UInt64, size: UInt64)]) {
        state.withLock { state in
            guard let placement = state.placement, !placement.decodes, placement.withdrawn == nil,
                bars.contains(where: { Self.overlaps($0, (placement.address, size)) })
            else { return }
            withdraw(.anotherBAR, in: &state)
        }
    }

    // The region at `address`, for the vCPU's line before it stops; nil outside the BAR's place and the one it left.
    func state(at address: UInt64) -> String? {
        let now = ContinuousClock.now
        return state.withLock { state -> String? in
            guard let placement = state.placement else { return nil }
            guard address >= placement.address, address - placement.address < size else {
                guard let previous = state.previous, address >= previous.address, address - previous.address < size
                else { return nil }
                let there = placement.decodes ? "decodes" : "stopped decoding"
                return "BAR \(bar) left \(ProcessorIdentity.hex(previous.address)) "
                    + "\(Self.milliseconds(now - previous.left)) before for \(ProcessorIdentity.hex(placement.address)), "
                    + "where it \(there); a fault there gets no page"
            }
            let offset = (address - placement.address) / page * page
            let place =
                placement.decodes
                ? "BAR \(bar) decodes at \(ProcessorIdentity.hex(placement.address)), placed \(Self.milliseconds(now - placement.since)) before"
                : "BAR \(bar) stopped decoding at \(ProcessorIdentity.hex(placement.address)) \(Self.milliseconds(now - placement.since)) before"
            let mapping = state.mappings.first { Self.covers($0, offset) }?.value
            let held =
                if state.scratch.contains(offset) {
                    "has a scratch page"
                } else if let mapping {
                    placement.decodes && !mapping.shown ? "is mapped but did not reach BAR \(bar)'s place" : "is mapped"
                } else {
                    "is a hole"
                }
            let why =
                if let withdrawn = placement.withdrawn {
                    "stale accesses get no scratch page since \(withdrawn.reason.rawValue) \(Self.milliseconds(now - withdrawn.at)) before"
                } else if let refusal = state.refusal, refusal.offset == offset {
                    "Hypervisor.framework refused its scratch page: \(refusal.reason)"
                } else {
                    "a translation fault there gets a page"
                }
            return "\(place); the page at offset \(ProcessorIdentity.hex(offset)) \(held); \(why)"
        }
    }

    private func withdraw(_ reason: Withdrawal, in state: inout State) {
        guard var placement = state.placement, !placement.decodes, placement.withdrawn == nil else { return }
        moveScratch(to: nil, in: &state)
        placement.withdrawn = (reason, .now)
        state.placement = placement
    }

    // Scratch pages follow the BAR to `base`, but not under a blob; a dropped page comes back on the next fault there.
    private func moveScratch(to base: UInt64?, in state: inout State) {
        guard let old = state.scratchBase else { return }
        for offset in state.scratch.sorted() {
            let follows = base != nil && !state.mappings.contains { Self.covers($0, offset) }
            do {
                try space.unmap(old + offset, page)
                if follows, let base { try space.map(scratch, base + offset, page) }
            } catch {
                Self.logger.error(
                    "The GPU's scratch page at \(offset) is dropped after an error: \(String(describing: error), privacy: .public)"
                )
                state.scratch.remove(offset)
                continue
            }
            if !follows { state.scratch.remove(offset) }
        }
    }

    private static func covers(_ mapping: (key: UInt64, value: Mapping), _ offset: UInt64) -> Bool {
        offset >= mapping.key && offset - mapping.key < mapping.value.length
    }

    // Neither end may pass the top of the address space.
    private static func overlaps(_ a: (address: UInt64, size: UInt64), _ b: (address: UInt64, size: UInt64)) -> Bool {
        a.address >= b.address ? a.address - b.address < b.size : b.address - a.address < a.size
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return "\(seconds * 1000 + attoseconds / 1_000_000_000_000_000) ms"
    }

    // Why the mapping cannot go at `offset`; nil when it can.
    private func refusal(offset: UInt64, mapping: Mapping, in state: State) -> Refusal? {
        let length = mapping.length
        guard offset % page == 0, length % page == 0, UInt64(mapping.host) % page == 0,
            mapping.host != 0
        else { return .unaligned(page: page) }
        guard length > 0, offset <= size, length <= size - offset else { return .outside }
        if let other = state.mappings.first(where: { $0.key < offset + length && offset < $0.key + $0.value.length }) {
            return .overlaps(offset: other.key)
        }
        return nil
    }
}
