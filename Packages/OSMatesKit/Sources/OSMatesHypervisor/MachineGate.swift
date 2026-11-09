import Darwin
import Foundation
import Synchronization

// Where a machine's vCPUs wait while anything holds them out of the guest (MachineHolds), and learn that it stops. A
// vCPU held there serves its mail (ADR-0064).
final class MachineGate: @unchecked Sendable {
    // `condition` guards `holds` and `inGuest`, which counts the vCPUs in the guest.
    private let condition = NSCondition()
    private var holds = MachineHolds()
    private var inGuest = 0
    // Every vCPU reads it on every exit.
    private let stopping = Atomic(false)

    var isStopping: Bool {
        stopping.load(ordering: .sequentiallyConsistent)
    }

    // The offset of the guest's counter for the vCPU to run with; nil once the machine stops. A vCPU held here is idle
    // (ADR-0076).
    func enter(serving cpu: VirtualCPU) -> UInt64? {
        condition.lock()
        defer { condition.unlock() }
        var isHeld = false
        defer { if isHeld { cpu.endIdle() } }
        while !holds.allowsGuest, !isStopping {
            if !isHeld {
                isHeld = true
                cpu.beginIdle()
            }
            guard cpu.hasMail else {
                condition.wait()
                continue
            }
            condition.unlock()
            cpu.serveMail()
            condition.lock()
        }
        guard !isStopping else { return nil }
        inGuest += 1
        return holds.counterOffset
    }

    // Only a hold waits for the last vCPU to leave.
    func leave() {
        condition.withLock {
            inGuest -= 1
            guard inGuest == 0, !holds.allowsGuest else { return }
            holds.guestStopped(at: mach_absolute_time())
            condition.broadcast()
        }
    }

    func wakeHeld() {
        condition.withLock { condition.broadcast() }
    }

    // Under the gate, so that the events `change` reports go out in the order the holds changed. With no vCPU in the
    // guest, the guest's counter stands still from now for a hold.
    @discardableResult
    func change<Value>(_ change: (inout MachineHolds, _ now: UInt64) -> Value) -> Value {
        condition.withLock {
            let now = mach_absolute_time()
            let value = change(&holds, now)
            if inGuest == 0 { holds.guestStopped(at: now) }
            condition.broadcast()
            return value
        }
    }

    func read<Value>(_ read: (MachineHolds, _ now: UInt64) -> Value) -> Value {
        condition.withLock { read(holds, mach_absolute_time()) }
    }

    // Returns once no vCPU runs the guest; its counter stands still meanwhile (ADR-0053).
    func holdForSnapshot(_ cpus: [VirtualCPU]) {
        change { holds, _ in holds.holdForSnapshot() }
        waitForVCPUsToLeave(cpus)
    }

    func releaseSnapshot() {
        change { holds, now in holds.releaseSnapshot(at: now) }
    }

    func waitForVCPUsToLeave(_ cpus: [VirtualCPU]) {
        while condition.withLock({ inGuest > 0 }), !isStopping {
            VirtualCPU.kick(cpus)
            condition.withLock { _ = condition.wait(until: Date.now.addingTimeInterval(0.01)) }
        }
    }

    // A restored machine's counter, which goes on from `saved` once the machine runs. Before any vCPU runs; returns the
    // offset each vCPU restores with.
    func continueCounter(from saved: UInt64) -> UInt64 {
        change { holds, now in
            holds.continueCounter(from: saved, at: now)
            return holds.counterOffset
        }
    }

    func stop() {
        stopping.store(true, ordering: .sequentiallyConsistent)
        condition.withLock { condition.broadcast() }
    }

    // How long the guest's counter has stood still so far.
    var frozenTime: Duration {
        Self.duration(ofTicks: read { holds, now in holds.frozenTicks(at: now) })
    }

    // Nil before any hold stopped the guest.
    var sinceLastHold: Duration? {
        read { holds, now in holds.lastHoldEnd.map { Self.duration(ofTicks: now &- $0) } }
    }

    // The guest's counter, from one reading of the host's, so that it stands exactly still during a hold.
    var guestTime: Duration {
        Self.duration(ofTicks: read { holds, now in holds.guestTicks(at: now) })
    }

    static func duration(ofTicks ticks: UInt64) -> Duration {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return .nanoseconds(Int128(ticks) * Int128(timebase.numer) / Int128(timebase.denom))
    }
}
