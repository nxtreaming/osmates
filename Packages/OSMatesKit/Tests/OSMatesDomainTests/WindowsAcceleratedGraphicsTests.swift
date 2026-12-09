import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// ADR-0193's amendment of 2026-12-07: every Windows machine on the engine with a display has 3D unless the person
// turns it off.
@Suite struct WindowsAcceleratedGraphicsTests {
    static func windows(display: DisplaySpec? = DisplaySpec(width: 2880, height: 1800, scale: 2))
        -> MachineConfiguration
    {
        MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: display, account: GuestAccount(user: "me"))
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    @Test func theTableGivesWindowsOnTheEngine3D() {
        #expect(VirtualMachineEngineKind.hypervisor.has(.acceleratedGraphics, for: .windows))
        #expect(!VirtualMachineEngineKind.virtualization.has(.acceleratedGraphics, for: .windows))
        #expect(GuestOperatingSystem.windows.acceleratedGraphicsByDefault)
        #expect(!GuestOperatingSystem.linux.acceleratedGraphicsByDefault)
        #expect(!GuestOperatingSystem.macOS.acceleratedGraphicsByDefault)
    }

    // A configuration written before 3D reached Windows has no setting, and reads as on; its memory saves with the GPU
    // stopped (ADR-0248).
    @Test func aMachineWithoutTheSettingHas3D() throws {
        let machine = Self.windows()
        try machine.validate()
        #expect(machine.acceleratedGraphics == nil)
        #expect(machine.isAcceleratedGraphicsOn && machine.hasAcceleratedGraphics)
        let spec = Self.spec(of: machine)
        try spec.validate()
        #expect(spec.acceleratedGraphics == true && spec.hasAcceleratedGraphics)
        #expect(machine.savesMemoryWithGPUStopped)
        #expect(machine.engineFacts.has.contains(.memorySnapshots))
        #expect(spec.engineFacts.has.contains(.memorySnapshots))
        #expect(MachineDetails(machine).acceleratedGraphics == true, "vm info's JSON says it")
    }

    // Off is the one choice written, so that a configuration without one stays on.
    @Test func turningItOffWritesFalseAndOnWritesNothing() throws {
        var machine = Self.windows()
        MachineSettingChange.acceleratedGraphics(false).apply(to: &machine)
        #expect(machine.acceleratedGraphics == false && !machine.hasAcceleratedGraphics)
        try machine.validate()
        let spec = Self.spec(of: machine)
        #expect(spec.acceleratedGraphics == nil && !spec.hasAcceleratedGraphics)
        #expect(machine.engineFacts.has.contains(.memorySnapshots))
        #expect(MachineDetails(machine).acceleratedGraphics == false)

        MachineSettingChange.acceleratedGraphics(true).apply(to: &machine)
        #expect(machine.acceleratedGraphics == nil && machine.hasAcceleratedGraphics)
    }

    // Linux keeps writing only true.
    @Test func linuxKeepsItsOwnDefault() {
        var linux = MachineConfiguration(
            name: "desk", operatingSystem: .linux, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        #expect(!linux.isAcceleratedGraphicsOn && !Self.spec(of: linux).hasAcceleratedGraphics)
        MachineSettingChange.acceleratedGraphics(true).apply(to: &linux)
        #expect(linux.acceleratedGraphics == true && Self.spec(of: linux).acceleratedGraphics == true)
        MachineSettingChange.acceleratedGraphics(false).apply(to: &linux)
        #expect(linux.acceleratedGraphics == nil)
        #expect(MachineDetails(linux).acceleratedGraphics == nil, "Linux's JSON is as before")
    }

    // A machine without a display has no GPU to accelerate, whatever its default says.
    @Test func aHeadlessMachineHasNone() throws {
        let headless = Self.windows(display: nil)
        try headless.validate()
        #expect(headless.isAcceleratedGraphicsOn && !headless.takesAcceleratedGraphics)
        #expect(!headless.hasAcceleratedGraphics && Self.spec(of: headless).acceleratedGraphics == nil)
        #expect(throws: AcceleratedGraphicsError.notOnThisMachine) {
            try MachineSettingChange.acceleratedGraphics(true).validate(for: Self.spec(of: headless))
        }
    }

    @Test func aSpecFileNamesItForWindows() throws {
        var spec = Self.spec(of: Self.windows())
        spec.acceleratedGraphics = true
        try spec.validate()
        spec.acceleratedGraphics = nil
        #expect(!spec.hasAcceleratedGraphics, "a spec file without the setting keeps the 2D GPU")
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
        let machine = Self.windows()
        let limits = ResourceLimits(of: machine, host: Self.host(aligning: bytes))
        let other = LinearTextureAlignment(format: "R16G16B16A16 float", bytes: bytes)
        #expect(limits.windowsAcceleratedGraphicsRefusal == .windowsSurfaceRows(other))
        #expect(LinearTextureAlignment.notMatchingWindowsSurfaces(limits.linearTextureAlignments) == other)
        #expect(ResourceLimits(of: machine, host: Self.host(aligning: 16)).windowsAcceleratedGraphicsRefusal == nil)
        #expect(
            ResourceLimits(of: machine, host: HostCapacity.fake).windowsAcceleratedGraphicsRefusal == nil, "unasked")
        var linux = machine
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

    // Turning it on is refused where the GPU would skew the guest's surfaces; turning it off is always taken.
    @Test func turningItOnNeedsTheGPUsRowAlignment() throws {
        let machine = Self.windows()
        let spec = Self.spec(of: machine)
        let refusing = ResourceLimits(of: machine, host: Self.host(aligning: 64))
        let refusal = try #require(refusing.windowsAcceleratedGraphicsRefusal)
        #expect(throws: refusal) {
            try MachineSettingChange.acceleratedGraphics(true).validate(for: spec, limits: refusing)
        }
        try MachineSettingChange.acceleratedGraphics(false).validate(for: spec, limits: refusing)
        try MachineSettingChange.acceleratedGraphics(true).validate(for: spec, limits: nil)
        let drawing = ResourceLimits(of: machine, host: Self.host(aligning: 16))
        try MachineSettingChange.acceleratedGraphics(true).validate(for: spec, limits: drawing)
    }

    // A start on the basic display has no GPU at all, 3D or not.
    @Test func theBasicDisplayHasNoGPU() {
        var basic = Self.spec(of: Self.windows())
        basic.basicDisplay = true
        #expect(!basic.hasVirtioGPU)
    }
}
