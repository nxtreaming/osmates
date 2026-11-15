import Foundation
import OSMatesTesting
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

    // A Windows guest's 3D needs the GPU to align its surfaces' rows to 16 bytes, as its driver does (ADR-0193,
    // amendment of 2026-11-15). The engine's limits carry the GPU's alignment; Virtualization.framework's never ask.
    static func host(aligning bytes: Int) -> HostCapacity {
        HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)),
            engineLinearTextureAlignments: [
                LinearTextureAlignment(format: "B8G8R8A8", bytes: 16),
                LinearTextureAlignment(format: "R16G16B16A16 float", bytes: bytes),
            ])
    }

    @Test(arguments: [64, 8]) func limitsSayWhereTheGPUWouldSkewWindowsSurfaces(_ bytes: Int) {
        let clone = Self.windows(origin: Self.base)
        let limits = ResourceLimits(of: clone, host: Self.host(aligning: bytes))
        let other = LinearTextureAlignment(format: "R16G16B16A16 float", bytes: bytes)
        #expect(limits.windowsAcceleratedGraphicsRefusal == .windowsSurfaceRows(other))
        #expect(LinearTextureAlignment.notMatchingWindowsSurfaces(limits.linearTextureAlignments) == other)
        #expect(ResourceLimits(of: clone, host: Self.host(aligning: 16)).windowsAcceleratedGraphicsRefusal == nil)
        #expect(ResourceLimits(of: clone, host: HostCapacity.fake).windowsAcceleratedGraphicsRefusal == nil, "unasked")
        var linux = clone
        linux.operatingSystem = .linux
        #expect(linux.engine == .virtualization)
        #expect(ResourceLimits(of: linux, host: Self.host(aligning: bytes)).linearTextureAlignments.isEmpty)
        #expect(
            AcceleratedGraphicsError.windowsSurfaceRows(LinearTextureAlignment(format: "R16G16B16A16 float", bytes: 64))
                .description
                == "This Mac's GPU aligns the rows of a linear R16G16B16A16 float texture to 64 bytes, and the "
                + "Windows 3D driver aligns its surfaces' rows to 16, so every Direct3D process that opened one would "
                + "read it skewed.")
    }

    #if DEBUG
        // Turning it on is refused where the GPU would skew the guest's surfaces; turning it off is always taken.
        @Test func turningItOnNeedsTheGPUsRowAlignment() throws {
            let refusing = ResourceLimits(of: Self.windows(origin: Self.base), host: Self.host(aligning: 64))
            let refusal = try #require(refusing.windowsAcceleratedGraphicsRefusal)
            #expect(throws: refusal) {
                try DeveloperAcceleratedGraphics.check(.acceleratedGraphics(true), limits: refusing)
            }
            try DeveloperAcceleratedGraphics.check(.acceleratedGraphics(false), limits: refusing)
            try DeveloperAcceleratedGraphics.check(.secureBoot(false), limits: refusing)
            try DeveloperAcceleratedGraphics.check(.acceleratedGraphics(true), limits: nil)
            let drawing = ResourceLimits(of: Self.windows(origin: Self.base), host: Self.host(aligning: 16))
            try DeveloperAcceleratedGraphics.check(.acceleratedGraphics(true), limits: drawing)
        }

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
