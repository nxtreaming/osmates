import Foundation
import Testing

@testable import OSMatesDomain

// ADR-0193, amendment of 2026-11-14.
@Suite struct DeveloperAcceleratedGraphicsTests {
    static let base = MachineOrigin(machine: VirtualMachineID(), name: "winbase")

    static func windows(origin: MachineOrigin? = nil) -> MachineConfiguration {
        MachineConfiguration(
            name: "gpu3d-dev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "dat"),
            origin: origin)
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    // What a Release build runs: the table, the setting's check and the spec keep Windows without 3D.
    @Test func theTableKeepsWindowsWithout3D() {
        let clone = Self.windows(origin: Self.base)
        #expect(!VirtualMachineEngineKind.hypervisor.has(.acceleratedGraphics, for: .windows))
        #expect(!clone.takesAcceleratedGraphics && !Self.spec(of: clone).takesAcceleratedGraphics)
        #expect(throws: AcceleratedGraphicsError.notOnThisMachine) {
            try MachineSettingChange.acceleratedGraphics(true).validate(for: Self.spec(of: clone))
        }
    }

    #if DEBUG
        @Test func onlyAWindowsClonesSettingIsTheSwitch() {
            let clone = Self.windows(origin: Self.base)
            #expect(DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(true), for: clone))
            #expect(DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(false), for: clone), "the way back")
            #expect(!DeveloperAcceleratedGraphics.isSwitch(.secureBoot(false), for: clone))
            #expect(!DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(true), for: Self.windows()), "the base")

            var template = clone
            template.templateSince = Date(timeIntervalSince1970: 1_791_400_000)
            #expect(!DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(true), for: template))

            var headless = clone
            headless.display = nil
            #expect(!DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(true), for: headless))

            var linux = clone
            linux.operatingSystem = .linux
            #expect(!DeveloperAcceleratedGraphics.isSwitch(.acceleratedGraphics(true), for: linux), "its own setting")
        }

        // The clone's next start has the accelerated GPU, without memory snapshots, as a Linux machine's does.
        @Test func aClonesSpecHasTheAcceleratedGPU() throws {
            var clone = Self.windows(origin: Self.base)
            clone.acceleratedGraphics = true
            try clone.validate()
            let spec = Self.spec(of: clone)
            try spec.validate()
            #expect(clone.hasAcceleratedGraphics && spec.hasAcceleratedGraphics)
            #expect(!clone.engineFacts.has.contains(.memorySnapshots))
            #expect(!spec.engineFacts.has.contains(.memorySnapshots))

            var basic = spec
            basic.basicDisplay = true
            #expect(!basic.hasVirtioGPU, "a start on the basic display has no GPU at all")

            var off = clone
            MachineSettingChange.acceleratedGraphics(false).apply(to: &off)
            #expect(off.acceleratedGraphics == nil && !Self.spec(of: off).hasAcceleratedGraphics)
        }

        // Any other Windows machine keeps refusing it, and a template made of a clone keeps it for its clones.
        @Test func aMachineThatIsNoCloneIsRefused() throws {
            var base = Self.windows()
            base.acceleratedGraphics = true
            #expect(throws: VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine)) {
                try base.validate()
            }
            #expect(!base.hasAcceleratedGraphics)

            var template = Self.windows(origin: Self.base)
            template.acceleratedGraphics = true
            template.templateSince = Date(timeIntervalSince1970: 1_791_400_000)
            try template.validate()

            var headless = Self.windows(origin: Self.base)
            headless.display = nil
            headless.acceleratedGraphics = true
            #expect(throws: VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine)) {
                try headless.validate()
            }
        }
    #endif
}
