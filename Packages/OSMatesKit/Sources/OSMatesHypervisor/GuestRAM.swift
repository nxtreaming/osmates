import Hypervisor

// From hv_vm_allocate, whose pages the worker's footprint counts once however the host and the guest share them
// (ADR-0097).
final class GuestRAM: Sendable {
    let memory: GuestMemory

    init(base: UInt64, size: UInt64) throws {
        var pointer: UnsafeMutableRawPointer?
        try check(hv_vm_allocate(&pointer, Int(size), hv_allocate_flags_t(HV_ALLOCATE_DEFAULT)), "hv_vm_allocate")
        guard let pointer else {
            throw HypervisorError.call("hv_vm_allocate", hv_return_t(truncatingIfNeeded: HV_ERROR))
        }
        memory = GuestMemory(base: base, size: size, pointer: pointer)
    }

    func map() throws {
        try check(
            hv_vm_map(
                memory.pointer, memory.base, Int(memory.size),
                hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)),
            "hv_vm_map")
    }

    // After the machine's end destroyed the VM.
    deinit {
        hv_vm_deallocate(memory.pointer, Int(memory.size))
    }
}
