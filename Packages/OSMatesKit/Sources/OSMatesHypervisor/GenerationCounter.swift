import Foundation
import OSMatesDomain
import Synchronization

// The VM Generation ID of Microsoft's paper, handed over as QEMU's vmgenid does (docs/specs/vmgenid.rst, ADR-0064).
// The table loader allocates `etc/vmgenid_guid` in the guest's memory, patches its address into the DSDT's VGIA and
// writes the value's address into `etc/vmgenid_addr`, which is when the engine writes the value there. The blob is the
// same for every generation, as the firmware measures it into PCR 1.
final class GenerationCounter: Resettable, Sendable {
    static let blobFile = "etc/vmgenid_guid"
    static let addressFile = "etc/vmgenid_addr"
    static let blobSize = 4096
    // Past an ACPI table header, so that the firmware never takes the blob for a table.
    static let valueOffset = 40
    static let valueSize = 16

    private let memory: GuestMemory
    private let state: Mutex<State>

    private struct State {
        var generation: MachineGeneration
        // Where the guest keeps the value, and the value it holds there.
        var address: UInt64?
        var written: UUID?
    }

    init(memory: GuestMemory, generation: MachineGeneration) {
        self.memory = memory
        state = Mutex(State(generation: generation))
    }

    var files: [FirmwareConfiguration.File] {
        [
            FirmwareConfiguration.File(name: Self.blobFile, data: Data(count: Self.blobSize)),
            FirmwareConfiguration.File(name: Self.addressFile, data: Data(count: 8)) { [self] data in
                guestWrote(data)
            },
        ]
    }

    // The firmware finds the value's place again after a reset.
    func reset() {
        state.withLock { state in
            state.address = nil
            state.written = nil
        }
    }

    // The value's address, little-endian, from WRITE_POINTER. EDK2 writes 0 when it rolls its tables back, before it
    // frees the blob. An address outside memory is ignored, as nothing could read the value there.
    private func guestWrote(_ data: Data) {
        guard data.count == 8 else { return }
        let address = data.le(UInt64.self, at: 0)
        state.withLock { state in
            guard address != 0 else {
                state.address = nil
                state.written = nil
                return
            }
            guard memory.host(address, count: Self.valueSize) != nil else { return }
            write(state.generation.value, at: address)
            state.address = address
            state.written = state.generation.value
        }
    }

    private func write(_ value: UUID, at address: UInt64) {
        memory.write(Data(value.mixedEndianBytes), at: address)
    }

    // MARK: - Saved state

    // Where the guest keeps the value, and which value it holds.
    struct SavedState: Codable, Equatable, Sendable {
        var address: UInt64?
        var value: UUID?
    }

    var saved: SavedState {
        state.withLock { SavedState(address: $0.address, value: $0.written) }
    }

    // Before any vCPU runs. A machine whose generation is not the saved one's writes it over the value the guest holds;
    // true when the guest is to be notified once its vCPUs run.
    func restore(_ saved: SavedState) throws -> Bool {
        if let address = saved.address {
            guard memory.host(address, count: Self.valueSize) != nil else {
                throw DeviceState.invalid("the VM generation counter", "keeps its value outside memory")
            }
        }
        return state.withLock { state in
            state.address = saved.address
            state.written = saved.value
            guard let address = saved.address, saved.value != state.generation.value else { return false }
            write(state.generation.value, at: address)
            state.written = state.generation.value
            return true
        }
    }
}
