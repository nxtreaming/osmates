import Foundation
import OSMatesDomain
import Testing

// A suspended machine's record, its folder in the bundle and how a spec names it (ADR-0064).
@Suite struct SuspensionTests {
    let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100.7), hostBuild: "26A434", bytes: 5_200_000_000,
        flushed: true, withoutNetwork: true, networkPath: .direct)

    @Test func roundTripsAsJSONInWholeSeconds() throws {
        let decoded = try Suspension.decode(suspension.encoded())

        #expect(decoded == suspension)
        #expect(decoded.savedAt == Date(timeIntervalSince1970: 1_790_000_100))
    }

    // Its resume has the Rosetta share its run had, whatever the setting says by then (ADR-0134).
    @Test func recordsRosetta() throws {
        #expect(try Suspension.decode(suspension.encoded()).rosetta == nil, "absent is none")
        var withRosetta = suspension
        withRosetta.rosetta = true
        let object = try #require(JSONSerialization.jsonObject(with: withRosetta.encoded()) as? [String: Any])
        #expect(object["rosetta"] as? Bool == true)
        #expect(try Suspension.decode(withRosetta.encoded()) == withRosetta)
    }

    @Test func saysWhenItWasSavedWhatItTakesAndWhetherTheDisksWereFlushed() {
        let size = UInt64(5_200_000_000).formatted(.byteCount(style: .file))
        #expect(suspension.summary == "saved 2026-09-21T14:15:00Z, \(size), its disks flushed")
        var unflushed = suspension
        unflushed.flushed = false
        #expect(unflushed.summary.hasSuffix("its disks not flushed"))
    }

    @Test func isFinalAndNamed() {
        #expect(VirtualMachineState.suspended.isFinal)
        #expect(VirtualMachineState.suspended.rawValue == "suspended")
    }

    @Test func liesInTheBundleAndIsStagedBesideIt() {
        let bundle = MachineBundle(url: URL(filePath: "/lib/m.osmate", directoryHint: .isDirectory))

        #expect(bundle.suspension.url.path == "/lib/m.osmate/suspended")
        #expect(bundle.suspension.record.path == "/lib/m.osmate/suspended/suspension.json")
        #expect(bundle.suspension.savedState.memory.path == "/lib/m.osmate/suspended/memory.bin")
        #expect(bundle.suspension.staged.url.path == "/lib/m.osmate/.suspended.saving")
    }

    @Test func describesAResumeWithTheGICsPath() {
        let savedAt = Date(timeIntervalSince1970: 1_790_000_100)
        #expect(
            RestoredMemory(savedAt: savedAt, interruptController: .frameworkState).description
                == "resumed from memory saved 2026-09-21T14:15:00Z, the GIC through hv_gic_set_state")
        #expect(
            RestoredMemory(savedAt: savedAt, interruptController: .registers).description
                == "resumed from memory saved 2026-09-21T14:15:00Z, the GIC through its registers")
        #expect(RestoredMemory(savedAt: savedAt).description == "resumed from memory saved 2026-09-21T14:15:00Z")
        #expect(
            VirtualMachineEvent.Kind.resumedFromMemory(RestoredMemory(savedAt: savedAt)).description
                == "resumed from memory saved 2026-09-21T14:15:00Z")
    }
}

extension VirtualMachineSpecTests {
    @Test func carriesTheSuspensionPlaceAndNamesItsSavedStateSource() throws {
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
        spec.suspension = URL(filePath: "/lib/m.osmate/suspended", directoryHint: .isDirectory)
        spec.savedState = .suspension

        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(spec))

        #expect(decoded.savedState == .suspension && decoded.suspension == spec.suspension)
        #expect(decoded.savedStateFiles?.url.path == "/lib/m.osmate/suspended")
        spec.savedState = .snapshot(URL(filePath: "/lib/m.osmate/snapshots/a", directoryHint: .isDirectory))
        #expect(spec.savedStateFiles?.url.path == "/lib/m.osmate/snapshots/a")
    }

    @Test func refusesToResumeASuspensionWithoutItsPlace() {
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
        spec.savedState = .suspension

        #expect(throws: VirtualMachineSpecError.noSuspensionPlace) { try spec.validate() }
    }
}

extension MachineConfigurationTests {
    @Test func aLibraryMachineSuspendsIntoItsBundle() {
        let bundle = MachineBundle(url: URL(filePath: "/lib/m.osmate", directoryHint: .isDirectory))

        #expect(configuration().spec(in: bundle).suspension == bundle.suspension.url)
    }

    @Test func ephemeralMachinesHaveNoSuspensionPlace() {
        var machine = configuration()
        machine.isEphemeral = true

        #expect(machine.spec(in: MachineBundle(url: URL(filePath: "/lib/m.osmate"))).suspension == nil)
    }

    // A suspended machine's memory goes with a revert, so a policy that keeps memory saves it first.
    @Test func savesASuspendedMachinesMemoryBeforeARevert() {
        var machine = configuration()
        machine.snapshotPolicy.beforeReverting = true
        machine.snapshotPolicy.includesMemory = true
        #expect(machine.savedBeforeRevert(state: .suspended, pauseReason: nil) == .wholeMachine)
        machine.snapshotPolicy.includesMemory = false
        #expect(machine.savedBeforeRevert(state: .suspended, pauseReason: nil) == .disk(runningWorkIsLost: true))
    }
}
