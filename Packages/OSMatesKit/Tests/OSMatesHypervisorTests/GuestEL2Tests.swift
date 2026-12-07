import Foundation
import Hypervisor
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// ADR-0205: a machine with nested virtualization gets EL2, its tables say so, and its saved state keeps EL2's registers;
// a machine without it is as it was.
@Suite struct GuestEL2Tests {
    static let el2 = GuestEL2(maintenanceInterrupt: 25, physicalTimerInterrupt: 26)
    // A Mac whose Hypervisor.framework takes a 40-bit guest address space; a runner that is itself a VM has none.
    static let takesTheAddressSize: Bool = {
        var bits: UInt32 = 0
        return hv_vm_config_get_max_ipa_size(&bits) == HV_SUCCESS && bits >= 40
    }()

    // MARK: - The VM's configuration

    final class EL2Calls: @unchecked Sendable {
        var count = 0
    }

    @Test(.enabled(if: takesTheAddressSize)) func aMachineWithoutItAsksNothingAndGetsNoEL2() throws {
        let calls = EL2Calls()
        let configuration = try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: false).make(
            support: FakeNestedVirtualizationSupport(isSupported: false)
        ) { _ in
            calls.count += 1
            return hv_return_t(HV_SUCCESS)
        }

        var enabled = true
        #expect(hv_vm_config_get_el2_enabled(configuration, &enabled) == HV_SUCCESS && !enabled)
        var bits: UInt32 = 0
        #expect(hv_vm_config_get_ipa_size(configuration, &bits) == HV_SUCCESS && bits == 36)
        #expect(calls.count == 0)
    }

    @Test func aMacWithoutItRefusesTheMachineBeforeAnyVM() {
        let calls = EL2Calls()
        for support in [FakeNestedVirtualizationSupport(isSupported: false), nil] {
            #expect(throws: HypervisorError.nestedVirtualizationUnsupported) {
                try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: true).make(support: support) {
                    _ in
                    calls.count += 1
                    return hv_return_t(HV_SUCCESS)
                }
            }
        }
        #expect(calls.count == 0)
        #expect(
            HypervisorError.nestedVirtualizationUnsupported.description
                == "This Mac doesn't offer nested virtualization, which needs an M3 chip or later. Turn it off in the "
                + "machine's settings to start the machine.")
    }

    @Test(.enabled(if: takesTheAddressSize)) func aMacWithItEnablesEL2() throws {
        let calls = EL2Calls()
        _ = try VirtualMachineConfiguration(addressBits: 40, nestedVirtualization: true).make(
            support: FakeNestedVirtualizationSupport(isSupported: true)
        ) { _ in
            calls.count += 1
            return hv_return_t(HV_SUCCESS)
        }
        #expect(calls.count == 1)

        let unsupported = hv_return_t(truncatingIfNeeded: HV_UNSUPPORTED)
        #expect(throws: HypervisorError.call("hv_vm_config_set_el2_enabled", unsupported)) {
            try VirtualMachineConfiguration(addressBits: 40, nestedVirtualization: true).make(
                support: FakeNestedVirtualizationSupport(isSupported: true)
            ) { _ in unsupported }
        }
    }

    // A machine of the Mac's pages asks nothing of the granule; one of 4 KiB asks once, and a refusal stops it before
    // any VM exists.
    @Test(.enabled(if: takesTheAddressSize)) func asksForAGranuleOnlyBelowTheMacsPage() throws {
        let calls = EL2Calls()
        let standard = try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: false).make(
            support: nil,
            setGranule: { _, _ in
                calls.count += 1
                return hv_return_t(HV_SUCCESS)
            })
        var granule = HV_IPA_GRANULE_4KB
        #expect(hv_vm_config_get_ipa_granule(standard, &granule) == HV_SUCCESS && granule == HV_IPA_GRANULE_16KB)
        #expect(calls.count == 0)

        let small = try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: false, granule: .fourKiB)
            .make(support: nil)
        #expect(hv_vm_config_get_ipa_granule(small, &granule) == HV_SUCCESS && granule == HV_IPA_GRANULE_4KB)
        var bits: UInt32 = 0
        #expect(hv_vm_config_get_ipa_size(small, &bits) == HV_SUCCESS && bits == 36)

        let unsupported = hv_return_t(truncatingIfNeeded: HV_UNSUPPORTED)
        #expect(throws: HypervisorError.call("hv_vm_config_set_ipa_granule", unsupported)) {
            try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: false, granule: .fourKiB).make(
                support: nil, setGranule: { _, _ in unsupported })
        }
    }

    // Hypervisor.framework's own setter, on a Mac that gives EL2, which the configuration then holds.
    @Test func theFrameworksSetterTakesEL2WhereTheMacGivesIt() throws {
        var supported = false
        guard hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS, supported else { return }
        let configuration = try VirtualMachineConfiguration(addressBits: 36, nestedVirtualization: true).make(
            support: FakeNestedVirtualizationSupport(isSupported: true))
        var enabled = false
        #expect(hv_vm_config_get_el2_enabled(configuration, &enabled) == HV_SUCCESS && enabled)
    }

    // MARK: - The vCPUs

    @Test func startsAtEL2WithEveryExceptionMasked() {
        #expect(GuestEL2.startState & 0xF == 0b1001, "EL2h")
        #expect(GuestEL2.startState & 0x3C0 == 0x3C0, "D, A, I and F masked")
        #expect(GuestEL2.isAtEL2(cpsr: GuestEL2.startState))
        #expect(!GuestEL2.isAtEL2(cpsr: 0x3C5) && !GuestEL2.isAtEL2(cpsr: 0x3C4) && !GuestEL2.isAtEL2(cpsr: 0))
        #expect(GuestEL2.isAtEL2(cpsr: 0x8))
    }

    // EC 0x18 with IL, then Op0, Op2, Op1, CRn, Rt, CRm and the direction (ARM DDI 0487, ESR_EL2.ISS).
    static func syndrome(op0: UInt64, op1: UInt64, crn: UInt64, crm: UInt64, op2: UInt64, rt: UInt64, read: Bool)
        -> UInt64
    {
        0x18 << 26 | 1 << 25 | op0 << 20 | op2 << 17 | op1 << 14 | crn << 10 | rt << 5 | crm << 1 | (read ? 1 : 0)
    }

    @Test func passesCNTHCTLAndMDCCINTThroughWhateverRegisterHoldsThem() {
        for rt: UInt64 in [0, 5, 31] {
            for read in [true, false] {
                let counter = Self.syndrome(op0: 3, op1: 4, crn: 14, crm: 1, op2: 0, rt: rt, read: read)
                #expect(GuestEL2.passedThrough[GuestEL2.encoding(ofSyndrome: counter)]?.name == "CNTHCTL_EL2")
                #expect(VirtualCPU.trappedRegister(syndrome: counter).hasSuffix("S3_4_C14_C1_0"))
                let debug = Self.syndrome(op0: 2, op1: 0, crn: 0, crm: 2, op2: 0, rt: rt, read: read)
                #expect(GuestEL2.passedThrough[GuestEL2.encoding(ofSyndrome: debug)]?.name == "MDCCINT_EL1")
            }
        }
        let cycles = Self.syndrome(op0: 3, op1: 3, crn: 9, crm: 13, op2: 0, rt: 3, read: true)
        #expect(GuestEL2.passedThrough[GuestEL2.encoding(ofSyndrome: cycles)] == nil, "PMCCNTR_EL0 still reads 0")
    }

    @Test func savesEveryEL2RegisterButTheTimersViewOfTheCount() {
        let names = GuestEL2.registers.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(!names.contains("CNTHP_TVAL_EL2"))
        #expect(names.last == "HCR_EL2", "written last")
        #expect(names.contains("CNTHCTL_EL2") && names.contains("CNTVOFF_EL2") && names.contains("VTTBR_EL2"))
        let saved = Set(VirtualCPU.savedRegisters.map { $0.register.rawValue })
        #expect(GuestEL2.registers.allSatisfy { !saved.contains($0.register.rawValue) }, "apart from EL0 and EL1's")
        #expect(VirtualCPU.name(of: UInt32(HV_SYS_REG_HCR_EL2.rawValue)) == "HCR_EL2")
    }

    @Test func savesTheGICsHypervisorInterfaceWithItsListRegisters() {
        #expect(GuestEL2.listRegisters(fromTypeRegister: 0x9000_0003) == 4)
        let registers = GuestEL2.interfaceRegisters(listRegisters: 4)
        #expect(registers.first == .system(HV_GIC_ICC_REG_SRE_EL2))
        #expect(registers.last == .control(HV_GIC_ICH_REG_HCR_EL2), "enabled last")
        #expect(registers.count == 2 + 2 + 4 + 1)
        #expect(
            registers.contains(.control(HV_GIC_ICH_REG_LR3_EL2))
                && !registers.contains(.control(HV_GIC_ICH_REG_LR4_EL2)))
        #expect(Set(registers.map(\.id)).count == registers.count)
        #expect(GuestEL2.interfaceRegisters(listRegisters: 40).count == 2 + 2 + 16 + 1, "at most 16")
    }

    // MARK: - The virtual timer at EL2

    @Test func checksTheTimerAfterItsDeadlinesGrace() {
        let grace = LateTimerWatch.grace
        #expect(grace > 0 && LateTimerWatch.recheck > grace)
        #expect(LateTimerWatch.nextCheck(deadline: nil, now: 1000) == nil)
        #expect(LateTimerWatch.nextCheck(deadline: 5000, now: 1000) == 5000 + grace)
        #expect(!LateTimerWatch.isLate(deadline: 5000, now: 5000 + grace - 1))
        #expect(LateTimerWatch.isLate(deadline: 5000, now: 5000 + grace))
        // Once it is late, the next check waits, so a vCPU that holds the interrupt is not kicked at every exit.
        let now = 5000 + grace + 1
        #expect(LateTimerWatch.nextCheck(deadline: 5000, now: now) == now + LateTimerWatch.recheck)
    }

    // EDK2's tick handler reloads CVAL only while ISTATUS is set.
    @Test func showsTheTimerConditionInISTATUS() {
        let (enable, mask, status) = (LateTimerWatch.enable, LateTimerWatch.interruptMask, LateTimerWatch.status)
        #expect(LateTimerWatch.control(enable, compare: 5000, now: 5000) == enable | status, "the count reached CVAL")
        #expect(LateTimerWatch.control(enable, compare: 5000, now: 4999) == enable)
        #expect(LateTimerWatch.control(enable | status, compare: 5000, now: 4999) == enable, "CVAL moved on")
        #expect(LateTimerWatch.control(enable | mask, compare: 5000, now: 6000) == enable | mask | status)
        #expect(LateTimerWatch.deadline(control: enable, compare: 5000) == 5000)
        #expect(LateTimerWatch.deadline(control: enable | status, compare: 5000) == 5000)
        #expect(LateTimerWatch.deadline(control: enable | mask, compare: 5000) == nil, "masked")
        #expect(LateTimerWatch.deadline(control: 0, compare: 5000) == nil, "off")
    }

    // KVM at EL2 loads its guest's CVAL with that guest's CNTVOFF_EL2.
    @Test func countsTheTimerFromTheGuestsOwnOffset() {
        let offset = LateTimerWatch.offset(framework: 1000, guest: 4000)
        #expect(offset == 5000)
        #expect(!LateTimerWatch.isLate(deadline: 5000, now: 10_000 - offset))
        #expect(LateTimerWatch.offset(framework: .max, guest: 2) == 1, "the counter's arithmetic wraps")
    }

    // MARK: - The device tree

    static func tree(el2: GuestEL2?) -> DeviceTreeNode {
        MachineDescription(
            cpuCount: 4, memorySize: 1 << 30, distributorSize: 0x1_0000,
            redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x1_0000,
            messageInterrupts: 96..<160, tpm: .fifo, el2: el2
        ).deviceTree()
    }

    static func property(_ name: String, of node: String, in tree: DeviceTreeNode) -> Data? {
        tree.children.first { $0.name == node }?.properties.first { $0.name == name }?.value
    }

    static func cells(_ values: [UInt32]) -> Data {
        values.reduce(into: Data()) { data, cell in
            data.append(contentsOf: withUnsafeBytes(of: cell.bigEndian, Array.init))
        }
    }

    @Test func givesTheMaintenanceInterruptAndPSCIThroughSMC() throws {
        let tree = Self.tree(el2: Self.el2)
        #expect(Self.property("interrupts", of: "intc@8000000", in: tree) == Self.cells([1, 9, 4]), "PPI 9, INTID 25")
        #expect(Self.property("method", of: "psci", in: tree) == Data("smc\0".utf8))
        #expect(
            Self.property("interrupts", of: "timer", in: tree)
                == Self.cells([1, 13, 4, 1, 14, 4, 1, 11, 4, 1, 10, 4]), "the EL2 physical timer is PPI 10")
    }

    @Test func aMachineWithoutItHasTheTreeItHad() {
        let tree = Self.tree(el2: nil)
        #expect(Self.property("interrupts", of: "intc@8000000", in: tree) == nil)
        #expect(Self.property("method", of: "psci", in: tree) == Data("hvc\0".utf8))
        let before = MachineDescription(
            cpuCount: 4, memorySize: 1 << 30, distributorSize: 0x1_0000,
            redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x1_0000,
            messageInterrupts: 96..<160, tpm: .fifo
        ).deviceTree()
        #expect(tree.encoded() == before.encoded())
    }

    // MARK: - ACPI

    static func tables(cpuCount: Int, el2: GuestEL2?) throws -> Data {
        let files = ACPITables(
            cpuCount: cpuCount, caches: ProcessorCacheTests.thisMac, redistributorRegion: HypervisorLimitsTests.region,
            messageInterrupts: 96..<160, tpm: .fifo, batterySerial: "0123456789AB",
            el2: el2
        ).files()
        return try #require(files.first { $0.name == ACPITables.tablesFile }).data
    }

    // Each table's signature and offset in the loader's blob, 8-byte aligned one after the other.
    static func offsets(in blob: Data) -> [String: Int] {
        var offsets: [String: Int] = [:]
        var offset = 0
        while offset + 8 <= blob.count {
            let signature = String(decoding: blob[offset..<offset + 4], as: UTF8.self)
            let length = blob[offset + 4..<offset + 8].reversed().reduce(0) { $0 << 8 | Int($1) }
            guard length > 0 else { break }
            offsets[signature] = offset
            offset = (offset + length + 7) / 8 * 8
        }
        return offsets
    }

    // Only the FADT's PSCI flags and each GICC's VGIC maintenance interrupt differ, which the loader's checksums cover.
    @Test func givesTheMaintenanceInterruptInTheMADTAndPSCIThroughSMCInTheFADT() throws {
        let cpuCount = 3
        let without = try Self.tables(cpuCount: cpuCount, el2: nil)
        let with = try Self.tables(cpuCount: cpuCount, el2: Self.el2)
        #expect(without.count == with.count)
        let offsets = Self.offsets(in: with)
        let fadt = try #require(offsets["FACP"])
        let madt = try #require(offsets["APIC"])
        #expect(offsets["GTDT"] != nil)

        #expect(without[fadt + 129] == 0b11, "PSCI_COMPLIANT and PSCI_USE_HVC")
        #expect(with[fadt + 129] == 0b01, "PSCI_COMPLIANT, through SMC")
        for index in 0..<cpuCount {
            let gicc = madt + 44 + 80 * index
            #expect(with[gicc] == 0x0B && with[gicc + 1] == 80)
            #expect(Array(with[gicc + 56..<gicc + 60]) == [25, 0, 0, 0], "vCPU \(index)'s VGIC maintenance interrupt")
            #expect(Array(without[gicc + 56..<gicc + 60]) == [0, 0, 0, 0])
        }
        let differing = Set(with.indices.filter { with[$0] != without[$0] })
        let expected = Set([fadt + 129] + (0..<cpuCount).map { madt + 44 + 80 * $0 + 56 })
        #expect(differing == expected)
    }

    // MARK: - Saved state

    static func withEL2(_ cpu: VirtualCPU.SavedState) -> VirtualCPU.SavedState {
        var cpu = cpu
        cpu.systemRegisters += [
            RegisterValue(id: UInt32(HV_SYS_REG_VTTBR_EL2.rawValue), value: 0x1_0000_4000_0000),
            RegisterValue(id: UInt32(HV_SYS_REG_CNTHCTL_EL2.rawValue), value: 0b11),
            RegisterValue(id: UInt32(HV_SYS_REG_HCR_EL2.rawValue), value: 0x8000_0001),
        ]
        cpu.hypervisorInterface = GuestEL2.interfaceRegisters(listRegisters: 4).enumerated().map {
            RegisterValue(id: $1.id, value: UInt64($0) << 32 | 0xA0)
        }
        cpu.matrix = nil
        return cpu
    }

    static func state() -> MachineState {
        var state = SavedStates.state()
        state.cpus = state.cpus.map(withEL2)
        return state
    }

    static func host() -> MachineState.Host {
        var host = SavedStates.host(streamingVectorLength: nil)
        host.systemRegisters.formUnion(GuestEL2.registers.map { UInt32($0.register.rawValue) })
        host.hypervisorInterfaceRegisters = Set(GuestEL2.interfaceRegisters(listRegisters: 4).map(\.id))
        return host
    }

    @Test func roundTripsEL2sRegisters() throws {
        let state = Self.state()
        let decoded = try MachineState.decoded(from: try state.encoded())
        #expect(decoded == state)
        #expect(decoded.cpus.allSatisfy { $0.hypervisorInterface?.count == 9 && $0.matrix == nil })
        #expect(decoded.problems(on: Self.host()).isEmpty)
    }

    static func writes(of registers: [RegisterValue]) -> [VirtualCPU.RegisterWrite] {
        registers.map { .system(hv_sys_reg_t(rawValue: UInt16($0.id)), $0.value) }
    }

    // Written below EL2, EL2's registers read back, yet KVM's calls into EL2 fail after the restore.
    @Test func writesTheSystemRegistersAtEL2ThenTheSavedCPSR() throws {
        var saved = Self.withEL2(SavedStates.cpu(0))
        let cpsr = try #require(VirtualCPU.generalRegisters.firstIndex(of: HV_REG_CPSR))
        saved.registers[cpsr] = 0x6140_0005
        let system = VirtualCPU.systemRegisterWrites(of: saved, hasEL2: true)
        #expect(system.first == .general(HV_REG_CPSR, GuestEL2.startState), "at EL2h first")
        #expect(Array(system.dropFirst()) == Self.writes(of: saved.systemRegisters))
        #expect(system.last == .system(HV_SYS_REG_HCR_EL2, 0x8000_0001))
        let general = VirtualCPU.generalRegisterWrites(of: saved)
        #expect(general.count == VirtualCPU.generalRegisters.count)
        #expect(general[cpsr] == .general(HV_REG_CPSR, 0x6140_0005), "back at EL1h, where it was saved")
        #expect(!general.contains(.general(HV_REG_CPSR, GuestEL2.startState)))
    }

    @Test func aVCPUWithoutEL2WritesOnlyItsSystemRegisters() {
        let saved = SavedStates.cpu(1)
        #expect(VirtualCPU.systemRegisterWrites(of: saved, hasEL2: false) == Self.writes(of: saved.systemRegisters))
    }

    @Test func aStateWithoutEL2HoldsNoneOfIt() throws {
        let state = SavedStates.state()
        #expect(state.cpus.allSatisfy { $0.hypervisorInterface == nil })
        #expect(try MachineState.decoded(from: try state.encoded()) == state)
    }

    // A machine without the setting saves no key of it (ADR-0205 point 2).
    @Test func aStateWithoutEL2EncodesNoKeyOfIt() throws {
        var state = SavedStates.state()
        state.machine = MachineState.Machine(shape: Self.shape, devices: [])
        let plist = try PropertyListSerialization.propertyList(from: try state.encoded(), format: nil)
        let root = try #require(plist as? [String: Any])
        let shape = try #require((root["machine"] as? [String: Any])?["shape"] as? [String: Any])
        let cpus = try #require(root["cpus"] as? [[String: Any]])
        #expect(shape["nestedVirtualization"] == nil)
        #expect(cpus.count == 2 && cpus.allSatisfy { $0["hypervisorInterface"] == nil })

        var nested = Self.state()
        nested.machine = MachineState.Machine(shape: Self.shape, devices: [])
        nested.machine?.shape.nestedVirtualization = true
        let withEL2 = try #require(
            try PropertyListSerialization.propertyList(from: try nested.encoded(), format: nil) as? [String: Any])
        #expect(((withEL2["machine"] as? [String: Any])?["shape"] as? [String: Any])?["nestedVirtualization"] != nil)
        #expect((withEL2["cpus"] as? [[String: Any]])?.allSatisfy { $0["hypervisorInterface"] != nil } == true)
    }

    @Test func aVCPUWithoutEL2RefusesEL2sRegisters() {
        let problems = Self.state().problems(on: SavedStates.host(streamingVectorLength: nil))
        #expect(problems.contains("vCPU 0 holds VTTBR_EL2, CNTHCTL_EL2, HCR_EL2, which a vCPU here does not take"))
        #expect(problems.contains("vCPU 1 holds GIC hypervisor registers, which a vCPU here does not take"))
    }

    static let shape = MachineState.Shape(
        cpuCount: 2, memorySize: 8 << 30, disks: [MachineState.Disk(isReadOnly: false)], discDrives: 1,
        displays: 1, macAddress: nil, hasTPM: true, hasGenerationCounter: true, firmware: Data([1, 2, 3]))

    @Test func aStateOfTheOtherSettingIsAnotherShape() {
        let shape = Self.shape
        var nested = shape
        nested.nestedVirtualization = true

        #expect(shape.problems(on: shape).isEmpty && nested.problems(on: nested).isEmpty)
        #expect(
            nested.problems(on: shape) == [
                "it was saved with nested virtualization on, and the machine has nested virtualization off"
            ])
        #expect(
            shape.problems(on: nested) == [
                "it was saved with nested virtualization off, and the machine has nested virtualization on"
            ])
    }
}
