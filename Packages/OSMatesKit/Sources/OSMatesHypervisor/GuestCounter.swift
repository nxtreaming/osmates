// The guest's counters across a save (ADR-0064). The machine saves one value of the virtual counter, which every vCPU
// continues from through one vtimer offset. Hypervisor.framework offsets the guest's physical counter by the same
// offset, so CNTPCT_EL0 reads as CNTVCT_EL0 and both timers' deadlines keep their distance (the state probe).
enum GuestCounter {
    // CNTVCT_EL0 = mach_absolute_time() - offset (hv_vcpu_set_vtimer_offset). After the host restarts, `now` is usually
    // below `saved`, so the offset wraps.
    static func offset(continuing saved: UInt64, at now: UInt64) -> UInt64 {
        now &- saved
    }
}
