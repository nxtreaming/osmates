import Foundation
import Testing

@testable import OSMatesDomain

// What each boot does with the Windows 3D driver package, by the GPU the run has and the drivers Windows reports
// (ADR-0193).
@Suite struct WindowsGraphicsDriverTests {
    static let package = WindowsGraphicsDriver.current
    static let accelerated = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\3&11583659&0&18"#
    static let standard = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01\3&11583659&0&18"#
    static let viogpudo = "100.103.104.30200"
    static let version = "100.6.101.58000"

    static func device(
        _ instance: String, present: Bool, inf: String? = nil, version: String? = nil, problem: UInt32? = nil
    ) -> GuestDeviceDriver {
        GuestDeviceDriver(instance: instance, present: present, inf: inf, version: version, problem: problem)
    }

    @Test func thePackageIsTheReleasesZip() {
        #expect(Self.package.file.name == "viogpu3d-arm64x-signed.zip")
        #expect(Self.package.file.sha256 == "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f")
        #expect(Self.package.versions == [Self.version])
        #expect(Self.package.setupFileDigests == ["b5b05426e733c81f3991c195be01423f72ad80fac97cdde9b5d2e6198c8602c2"])
        #expect(WindowsGraphicsDriver.publishedSetupFile("oem3.inf") == #"C:\Windows\INF\oem3.inf"#)
        #expect(Self.package.stagingFolder == #"C:\Program Files\OSMates\Drivers\viogpu3d"#)
        #expect(Self.package.stagedFile == #"C:\Program Files\OSMates\Drivers\viogpu3d\viogpu3d-arm64x-signed.zip"#)
        #expect(
            Self.package.stagedSetupFile == #"C:\Program Files\OSMates\Drivers\viogpu3d\drivers\viogpu3d\viogpu3d.inf"#)
        #expect(WindowsGraphicsDriver.acceleratedGPUID.hasPrefix(WindowsGraphicsDriver.gpuID))
    }

    // The accelerated GPU on viogpudo, from the driver set or Windows' own ranking: the package, on that GPU alone.
    @Test func theAcceleratedGPUOnViogpudoGetsThePackage() {
        let devices = [
            Self.device(Self.accelerated, present: true, inf: "oem0.inf", version: Self.viogpudo),
            Self.device(Self.standard, present: false, inf: "oem0.inf", version: Self.viogpudo),
        ]
        #expect(Self.package.step(for: .accelerated, devices: devices) == .install(replacing: []))
        let bare = [Self.device(Self.accelerated, present: true, problem: 28)]
        #expect(Self.package.step(for: .accelerated, devices: bare) == .install(replacing: []), "no driver at all")
    }

    // Each boot after: nothing to install, and TdrDebugMode checked again.
    @Test func thePackageInPlaceIsKept() {
        let devices = [
            Self.device(Self.accelerated, present: true, inf: "oem4.inf", version: Self.version),
            Self.device(Self.standard, present: false, inf: "oem0.inf", version: Self.viogpudo),
        ]
        #expect(Self.package.step(for: .accelerated, devices: devices) == .keep)
        let lowercase = [
            Self.device(Self.accelerated.lowercased(), present: true, inf: "oem4.inf", version: Self.version)
        ]
        #expect(Self.package.step(for: .accelerated, devices: lowercase) == .keep, "Windows' IDs have no case")
    }

    // Only a present accelerated GPU takes it: the 2D GPU's instance, or the accelerated GPU's while it is not there,
    // never does.
    @Test func withoutTheAcceleratedGPUNothingIsInstalled() {
        let devices = [
            Self.device(Self.accelerated, present: false, inf: "oem0.inf", version: Self.viogpudo),
            Self.device(Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo),
        ]
        #expect(Self.package.step(for: .accelerated, devices: devices) == .none)
        #expect(Self.package.step(for: .accelerated, devices: []) == .none)
    }

    // An earlier release's package on the accelerated GPU: this one goes on, the older one out of the store.
    @Test func anOlderPackageIsReplaced() {
        var package = Self.package
        package.versions = ["100.7.0.0", Self.version]
        let devices = [
            Self.device(Self.accelerated, present: true, inf: "oem4.inf", version: Self.version),
            Self.device(Self.standard, present: false, inf: "oem0.inf", version: Self.viogpudo),
        ]
        #expect(package.step(for: .accelerated, devices: devices) == .install(replacing: ["oem4.inf"]))
    }

    // Round 0's case: a start with 3D off, the package bound to the 2D GPU as well, which fails with code 43 and shows
    // the firmware's framebuffer. The package goes, from both GPUs' instances; viogpudo then drives the 2D GPU.
    @Test func the2DGPUWithThePackageRemovesIt() {
        let devices = [
            Self.device(Self.accelerated, present: false, inf: "oem4.inf", version: Self.version),
            Self.device(Self.standard, present: true, inf: "oem4.inf", version: Self.version, problem: 43),
        ]
        #expect(Self.package.step(for: .standard, devices: devices) == .remove(["oem4.inf"]))
        let older = [Self.device(Self.accelerated, present: false, inf: "oem7.inf", version: "100.5.0.0")]
        var package = Self.package
        package.versions = [Self.version, "100.5.0.0"]
        #expect(package.step(for: .standard, devices: older) == .remove(["oem7.inf"]), "an earlier release's too")
    }

    // The 2D GPU on viogpudo, with the package bound to the accelerated GPU's instance alone: it goes too, so that the
    // package never waits in the store for a 2D GPU Windows has not seen yet.
    @Test func the2DGPUOnViogpudoStillRemovesThePackage() {
        let devices = [
            Self.device(Self.accelerated, present: false, inf: "oem4.inf", version: Self.version),
            Self.device(Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo),
        ]
        #expect(Self.package.step(for: .standard, devices: devices) == .remove(["oem4.inf"]))
        let clean = [Self.device(Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo)]
        #expect(Self.package.step(for: .standard, devices: clean) == .none)
    }

    @Test func aDeviceKeepsToWindowsWords() {
        #expect(Self.device(Self.accelerated, present: true, inf: "oem4.inf", version: Self.version).violation == nil)
        #expect(Self.device("PCI\\1", present: true, inf: "display.inf", version: "10.0", problem: 43).violation == nil)
        #expect(Self.device("", present: true).violation != nil)
        #expect(Self.device("PCI VEN", present: true).violation != nil)
        #expect(Self.device(String(repeating: "P", count: 201), present: true).violation != nil)
        #expect(Self.device("PCI", present: true, inf: #"C:\oem4.inf"#).violation != nil)
        #expect(Self.device("PCI", present: true, inf: "oem4.sys").violation != nil)
        #expect(Self.device("PCI", present: true, version: "1.2.3.4.5").violation != nil)
        #expect(Self.device("PCI", present: true, version: "1..2").violation != nil)
        #expect(Self.device("PCI", present: true, version: "1.70000").violation != nil)
        #expect(Self.device("PCI", present: true, problem: 256).violation != nil)
        #expect(Self.device("PCI", present: false, problem: 43).violation != nil)
    }
}
