import Foundation

// The probe's guest, run at EL1 with the MMU off by both vCPUs. X10 holds the vCPU's slot of the probe device and X12
// the virtual count at which it unmasks interrupts. It reports both counters as it starts, waits for that count, reports
// them again and unmasks IRQs. Each interrupt it takes is reported and ended, and a timer's turns that timer off first.
// Any other exception reports ESR_EL1 and waits.
enum GuestProgram {
    static let code: UInt64 = 0x4000_0000
    static let vectors: UInt64 = code + 0x800
    // Where QEMU's virt machine has its secure memory: free here, and outside the GIC's redistributor region.
    static let device: UInt64 = 0x0E00_0000
    static let slotSize: UInt64 = 0x40

    // In each vCPU's slot of the probe device.
    enum Report: UInt64 {
        case state = 0x00
        case virtualCount = 0x08
        case physicalCount = 0x10
        case interrupt = 0x18
        case exception = 0x20
    }

    static let running: UInt64 = 1
    static let unmasked: UInt64 = 2

    static var instructions: [UInt32] {
        let slot: UInt32 = 10
        let scratch: UInt32 = 11
        let threshold: UInt32 = 12
        return [
            A64.mrs(scratch, A64.virtualCount),
            A64.storeX(scratch, slot, Report.virtualCount.rawValue),
            A64.mrs(scratch, A64.physicalCount),
            A64.storeX(scratch, slot, Report.physicalCount.rawValue),
            A64.moveW(scratch, UInt32(running)),
            A64.storeW(scratch, slot, Report.state.rawValue),
            // wait:
            A64.waitForInterrupt,
            A64.mrs(scratch, A64.virtualCount),
            A64.compareX(scratch, threshold),
            A64.branch(.lower, by: -3),
            A64.storeX(scratch, slot, Report.virtualCount.rawValue),
            A64.mrs(scratch, A64.physicalCount),
            A64.storeX(scratch, slot, Report.physicalCount.rawValue),
            A64.moveW(scratch, UInt32(unmasked)),
            A64.storeW(scratch, slot, Report.state.rawValue),
            A64.unmaskInterrupts,
            // idle:
            A64.waitForInterrupt,
            A64.branch(by: -1),
        ]
    }

    // The vector table: an IRQ from the current level with SP_ELx at 0x280, every other entry reports.
    static var vectorTable: [UInt32] {
        let slot: UInt32 = 10
        let interrupt: UInt32 = 13
        let interruptEntry = [
            A64.mrs(interrupt, A64.acknowledgeGroup1),
            A64.storeW(interrupt, slot, Report.interrupt.rawValue),
            A64.compareW(interrupt, 27),
            A64.branch(.notEqual, by: 2),
            A64.msr(A64.virtualTimerControl, 31),
            A64.compareW(interrupt, 30),
            A64.branch(.notEqual, by: 2),
            A64.msr(A64.physicalTimerControl, 31),
            A64.msr(A64.endGroup1, interrupt),
            A64.exceptionReturn,
        ]
        let otherEntry = [
            A64.mrs(interrupt, A64.exceptionSyndrome),
            A64.storeX(interrupt, slot, Report.exception.rawValue),
            A64.waitForInterrupt,
            A64.branch(by: -1),
        ]
        return (0..<16).flatMap { entry in
            let body = entry == 5 ? interruptEntry : otherEntry
            return body + [UInt32](repeating: A64.waitForInterrupt, count: 32 - body.count)
        }
    }
}

// The few A64 instructions the probe's guest needs (ARM DDI 0487, C6).
enum A64 {
    // System registers by their op0, op1, CRn, CRm and op2, packed as hv_sys_reg_t packs them.
    static let virtualCount: UInt32 = 0xDF02
    static let physicalCount: UInt32 = 0xDF01
    static let virtualTimerControl: UInt32 = 0xDF19
    static let physicalTimerControl: UInt32 = 0xDF11
    static let acknowledgeGroup1: UInt32 = 0xC660
    static let endGroup1: UInt32 = 0xC661
    static let exceptionSyndrome: UInt32 = 0xC290

    static let waitForInterrupt: UInt32 = 0xD503_207F
    static let exceptionReturn: UInt32 = 0xD69F_03E0
    // MSR DAIFClr, #2.
    static let unmaskInterrupts: UInt32 = 0xD503_42FF

    enum Condition: UInt32 {
        case notEqual = 1
        case lower = 3
    }

    static func mrs(_ target: UInt32, _ register: UInt32) -> UInt32 {
        0xD520_0000 | register << 5 | target
    }

    static func msr(_ register: UInt32, _ source: UInt32) -> UInt32 {
        0xD500_0000 | register << 5 | source
    }

    static func storeX(_ source: UInt32, _ base: UInt32, _ offset: UInt64) -> UInt32 {
        0xF900_0000 | UInt32(offset / 8) << 10 | base << 5 | source
    }

    static func storeW(_ source: UInt32, _ base: UInt32, _ offset: UInt64) -> UInt32 {
        0xB900_0000 | UInt32(offset / 4) << 10 | base << 5 | source
    }

    static func moveW(_ target: UInt32, _ value: UInt32) -> UInt32 {
        0x5280_0000 | value << 5 | target
    }

    static func compareX(_ first: UInt32, _ second: UInt32) -> UInt32 {
        0xEB00_001F | second << 16 | first << 5
    }

    static func compareW(_ register: UInt32, _ value: UInt32) -> UInt32 {
        0x7100_001F | value << 10 | register << 5
    }

    static func branch(_ condition: Condition, by instructions: Int32) -> UInt32 {
        0x5400_0000 | (UInt32(bitPattern: instructions) & 0x7_FFFF) << 5 | condition.rawValue
    }

    static func branch(by instructions: Int32) -> UInt32 {
        0x1400_0000 | UInt32(bitPattern: instructions) & 0x3FF_FFFF
    }
}
