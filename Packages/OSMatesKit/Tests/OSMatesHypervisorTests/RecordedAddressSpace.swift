import Foundation
import Synchronization

@testable import OSMatesHypervisor

// The guest's addresses as Hypervisor.framework would hold the host-visible region's pages: what is mapped where, each
// call in order, and the calls that a real address space would refuse.
final class RecordedAddressSpace: Sendable {
    enum Call: Equatable {
        case map(address: UInt64, length: UInt64)
        case unmap(address: UInt64, length: UInt64)
    }

    struct Refused: Error {}

    struct State {
        var calls: [Call] = []
        // By guest address: the host address and the length.
        var mapped: [UInt64: (host: UInt, length: UInt64)] = [:]
        var violations: [String] = []
        var refusesMaps = false
    }

    private let state = Mutex(State())
    // The VM's stage 2 page, which Hypervisor.framework keeps every address, length and host address to.
    let page: UInt64

    init(page: UInt64 = 16384) {
        self.page = page
    }

    var current: State { state.withLock { $0 } }

    func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    // The calls since the last time.
    func takeCalls() -> [Call] {
        state.withLock { state in
            defer { state.calls.removeAll() }
            return state.calls
        }
    }

    var space: HostVisibleRegion.AddressSpace {
        HostVisibleRegion.AddressSpace(
            map: { [self, page] bytes, address, length in
                try state.withLock { state in
                    state.calls.append(.map(address: address, length: length))
                    if state.refusesMaps { throw Refused() }
                    if address % page != 0 || length % page != 0 || UInt64(UInt(bitPattern: bytes)) % page != 0 {
                        state.violations.append("a map off the pages at \(address)")
                    }
                    if state.mapped.contains(where: { $0.key < address + length && address < $0.key + $0.value.length })
                    {
                        state.violations.append("a map over a mapping at \(address)")
                    }
                    state.mapped[address] = (UInt(bitPattern: bytes), length)
                }
            },
            unmap: { [self] address, length in
                state.withLock { state in
                    state.calls.append(.unmap(address: address, length: length))
                    if state.mapped[address]?.length != length {
                        state.violations.append("an unmap of what is not mapped at \(address)")
                    }
                    state.mapped[address] = nil
                }
            })
    }
}
