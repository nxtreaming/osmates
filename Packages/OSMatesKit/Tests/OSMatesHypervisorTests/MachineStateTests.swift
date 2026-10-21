import Darwin
import Foundation
import Hypervisor
import Testing

@testable import OSMatesHypervisor

// ADR-0064: what a machine saves beside its memory, and what a restore checks it against.
@Suite struct MachineStateTests {
    @Test func roundTripsThroughABinaryPropertyList() throws {
        let state = SavedStates.state()
        let data = try state.encoded()

        #expect(data.starts(with: Data("bplist00".utf8)))
        #expect(try MachineState.decoded(from: data) == state)
    }

    @Test func isWrittenForTheUserOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-state-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "machine.plist")

        try SavedStates.state().write(to: file)

        #expect(try MachineState.read(from: file) == SavedStates.state())
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func refusesADamagedFile() {
        #expect(throws: HypervisorError.self) {
            try MachineState.decoded(from: Data("bplist00 not a property list".utf8))
        }
    }

    @Test func fitsTheMachineItWasSavedFrom() {
        #expect(SavedStates.state().problems(on: SavedStates.host()).isEmpty)
    }

    @Test func refusesAnotherFormat() {
        var state = SavedStates.state()
        state.format = MachineState.currentFormat + 1

        #expect(
            state.problems(on: SavedStates.host()) == [
                "it was saved in format \(MachineState.currentFormat + 1), and this build reads format "
                    + "\(MachineState.currentFormat)"
            ])
    }

    @Test(arguments: ["MIDR_EL1", "CTR_EL0", "CLIDR_EL1", "DCZID_EL0"])
    func refusesAnotherCPUModel(_ register: String) {
        var host = SavedStates.host()
        switch register {
        case "MIDR_EL1": host.processor.midr += 0x10
        case "CTR_EL0": host.processor.cacheType ^= 1 << 16
        case "CLIDR_EL1": host.processor.cacheLevels ^= 1
        default: host.processor.zeroBlock += 1
        }

        let problems = SavedStates.state().problems(on: host)

        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("\(register) is ") == true, "\(problems)")
    }

    @Test func refusesAFeatureTheHostLacks() {
        var host = SavedStates.host()
        // ID_AA64ISAR0_EL1.AES, bits 7:4, at 1 instead of 2.
        host.processor.features["ID_AA64ISAR0_EL1"] = 0x0221_1001_1121_0110

        #expect(
            SavedStates.state().problems(on: host) == [
                "ID_AA64ISAR0_EL1 bits 7:4 are 2 in the saved state and 1 here"
            ])
    }

    @Test func acceptsAFeatureTheHostAdded() {
        var host = SavedStates.host()
        host.processor.features["ID_AA64ISAR0_EL1"] = 0x1221_1001_1121_0120
        host.processor.features["ID_AA64ISAR2_EL1"] = 0x11

        #expect(SavedStates.state().problems(on: host).isEmpty)
    }

    // ID_AA64PFR0_EL1.FP, bits 19:16, is signed: 0xF means no floating point, below 0.
    @Test func comparesSignedFieldsAsSigned() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_1100_1111
        host.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_110F_1111

        #expect(
            state.problems(on: host) == ["ID_AA64PFR0_EL1 bits 19:16 are 0 in the saved state and 15 here"])

        state.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_110F_1111
        host.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_1100_1111
        #expect(state.problems(on: host).isEmpty)
    }

    // ID_AA64SMFR0_EL1 has a feature in each of most bits: F32F32 lost at bit 32 is not made up for by BI32I32 at 33.
    @Test func comparesSMEFeaturesBitByBit() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64SMFR0_EL1"] = 1 << 32
        host.processor.features["ID_AA64SMFR0_EL1"] = 1 << 33

        #expect(state.problems(on: host) == ["ID_AA64SMFR0_EL1 bit 32 is 1 in the saved state and 0 here"])
    }

    // ID_AA64DFR1_EL1 counts breakpoints in bits 15:8.
    @Test func comparesTheDebugCountsWhole() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64DFR1_EL1"] = 0x0F << 8
        host.processor.features["ID_AA64DFR1_EL1"] = 0x10 << 8

        #expect(state.problems(on: host).isEmpty)
        #expect(
            host.processor.problems(on: state.processor) == [
                "ID_AA64DFR1_EL1 bits 15:8 are 16 in the saved state and 15 here"
            ])
    }

    // The engine sets ID_AA64DFR0_EL1 at creation, and again at a restore.
    @Test func leavesTheDebugFeaturesToTheEngine() {
        var host = SavedStates.host()
        host.processor.features["ID_AA64DFR0_EL1"] = 0

        #expect(SavedStates.state().problems(on: host).isEmpty)
    }

    @Test func refusesAnotherNumberOfVCPUs() {
        #expect(
            SavedStates.state().problems(on: SavedStates.host(cpuCount: 4)) == ["it has 2 vCPUs and the machine 4"])
    }

    @Test func refusesValuesOutOfRange() {
        var state = SavedStates.state()
        state.cpus[1].vectors.removeLast()
        state.cpus[0].matrix?.vectors[3].append(0)
        state.interruptController.distributor.routes.removeLast()
        state.interruptController.redistributors[1].priorities.removeLast()

        #expect(
            state.problems(on: SavedStates.host()) == [
                "vCPU 0's SME registers are not of this host's vector length, 64 bytes",
                "vCPU 1's registers are incomplete",
                "its GIC has other interrupts than this host's, which has 160",
                "a redistributor's registers are missing",
            ])
    }

    @Test func refusesSMEOnAHostWithout() {
        #expect(
            SavedStates.state().problems(on: SavedStates.host(streamingVectorLength: nil)) == [
                "vCPU 0 used SME, which this host lacks", "vCPU 1 used SME, which this host lacks",
            ])
    }

    @Test func refusesAnotherVectorLength() {
        let problems = SavedStates.state().problems(on: SavedStates.host(streamingVectorLength: 32))

        #expect(problems.count == 2)
        #expect(problems.allSatisfy { $0.hasSuffix("are not of this host's vector length, 32 bytes") })
    }

    @Test func refusesASystemRegisterTheVCPUsHereDoNotTake() {
        var host = SavedStates.host()
        host.systemRegisters.remove(UInt32(HV_SYS_REG_CNTP_CVAL_EL0.rawValue))

        #expect(
            SavedStates.state().problems(on: host) == [
                "vCPU 0 holds CNTP_CVAL_EL0, which a vCPU here does not take",
                "vCPU 1 holds CNTP_CVAL_EL0, which a vCPU here does not take",
            ])
    }

    // A save that a reset overtook: vCPU 0 waited out the hold at the gate with the reset already counted.
    @Test func refusesAVCPUOnFromAnEarlierReset() {
        var state = SavedStates.state()
        state.cpus[0].power = .on(generation: 2)

        #expect(
            state.problems(on: SavedStates.host()) == [
                "vCPU 0 is on from reset 2, and the machine had reset 3 times"
            ])
    }

    // A save between a reset's last vCPU off and its vCPU 0 on, which nothing in the restored machine would finish.
    @Test func refusesAStateWithNoVCPUToRun() {
        var state = SavedStates.state()
        state.cpus[0].power = .off(start: nil)
        state.cpus[1].power = .off(start: VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0, generation: 2))

        #expect(state.problems(on: SavedStates.host()) == ["no vCPU is on or about to start"])
    }

    // As of the machine's reset 3: a start of an earlier reset is dropped, as the saved machine would have.
    @Test func startsEachVCPUAsItWasSaved() {
        let start = VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0x4100_0000, generation: 3)

        #expect(VirtualCPU.Power.on(generation: 3).start(atReset: 3) == .resume)
        #expect(
            VirtualCPU.Power.off(start: start).start(atReset: 3)
                == .firmware(entry: 0x4000_0000, context: 0x4100_0000))
        #expect(VirtualCPU.Power.off(start: start).start(atReset: 4) == nil)
        #expect(VirtualCPU.Power.off(start: nil).start(atReset: 3) == nil)
    }
}
