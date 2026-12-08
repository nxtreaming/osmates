import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesTesting
import Testing
import os

@testable import OSMatesHypervisor

// ADR-0193: a run gets the accelerated GPU from its 3D setting and a renderer that starts; any other keeps the 2D one.
@Suite(.timeLimit(.minutes(1))) struct EngineGraphicsTests {
    struct Failed: Error {}

    static let boot = FirmwareBoot(
        code: URL(filePath: "/tmp/firmware.fd"), variables: URL(filePath: "/tmp/nvram.bin"), processor: .standard)

    static func spec(
        memory: UInt64 = 4 << 30, basicDisplay: Bool? = nil, system: GuestOperatingSystem = .linux
    ) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: memory, boot: .firmware(boot), disks: [],
            display: DisplaySpec(width: 1280, height: 800), guestSystem: system, basicDisplay: basicDisplay)
    }

    static let venus: HypervisorEngine.GPURendererMaker = { _ in
        let renderer = FakeGPURenderer()
        renderer.update { $0.capsets[4] = (0, 160) }
        return renderer
    }

    // A render server whose bundle carries DXMT fills Direct3D's set too.
    static let direct3D: HypervisorEngine.GPURendererMaker = { _ in
        let renderer = FakeGPURenderer()
        renderer.update {
            $0.capsets[4] = (0, 160)
            $0.capsets[7] = (2, 8)
        }
        return renderer
    }

    static func graphics(
        _ spec: VirtualMachineSpec = spec(), accelerated: Bool = true, displays: Int = 1, restoring: Bool = false,
        limits: HypervisorLimits = HypervisorLimitsTests.mac,
        linearTextures: (any LinearTextureSupport)? = FakeLinearTextureSupport(),
        makeRenderer: HypervisorEngine.GPURendererMaker? = venus
    ) -> EngineGraphics? {
        HypervisorMachine.acceleratedGraphics(
            for: spec, accelerated: accelerated, displays: displays, restoring: restoring, limits: limits,
            linearTextures: linearTextures, makeRenderer: makeRenderer)
    }

    @Test func keepsThe2DGPUWithout3D() {
        #expect(Self.graphics(accelerated: false) == nil)
    }

    @Test func keepsThe2DGPUOnTheBasicDisplayForARestoreOrWithoutARenderer() {
        #expect(Self.graphics(Self.spec(basicDisplay: true)) == nil)
        #expect(Self.graphics(restoring: true) == nil, "saved memory is a 2D run's")
        #expect(Self.graphics(makeRenderer: nil) == nil)
        #expect(Self.graphics(makeRenderer: { _ in throw Failed() }) == nil, "a renderer that does not start")
        var headless = Self.spec()
        headless.display = nil
        #expect(Self.graphics(headless) == nil)
    }

    // Only a Debug build's Windows clone with its developer's own 3D driver has the renderer keep the images that
    // driver shares in shared memory; a run of the signed driver and a Linux guest keep the renderer as it was
    // (ADR-0193 point 11).
    @Test func sharesImagesForAWindowsCloneWithItsOwnDriverAlone() throws {
        let asked = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let recording: HypervisorEngine.GPURendererMaker = { sharesImages in
            asked.withLock { $0.append(sharesImages) }
            return try Self.direct3D(sharesImages)
        }
        var own = Self.spec(system: .windows)
        var linux = Self.spec()
        #if DEBUG
            own.ownGraphicsDriver = true
            linux.ownGraphicsDriver = true
        #endif
        for spec in [Self.spec(system: .windows), own, linux] {
            let graphics = try #require(Self.graphics(spec, makeRenderer: recording))
            graphics.gpu.stop()
        }
        #if DEBUG
            #expect(asked.withLock { $0 } == [false, true, false])
        #else
            #expect(asked.withLock { $0 } == [false, false, false])
        #endif
    }

    // The window after RAM, which the Mac's guest addresses hold, and Venus with it.
    @Test func startsTheRendererWithTheHostVisibleRegion() throws {
        let graphics = try #require(Self.graphics(displays: 2))
        defer { graphics.gpu.stop() }
        #expect(graphics.highWindow == MemoryMap.highPCIMemory(memorySize: 4 << 30))
        #expect(graphics.gpu.capsets == [1, 2, 4] && graphics.gpu.scanoutCount == 2)
    }

    // A Mac whose guest addresses stop short of the window runs the GPU without the region, and without Venus.
    @Test func leavesTheRegionOutWhereTheAddressesStopShort() throws {
        let small = HypervisorLimits(
            maximumCPUCount: 64, redistributorRegionSize: 256 * (128 << 10), defaultAddressBits: 33,
            maximumAddressBits: 33)
        let graphics = try #require(Self.graphics(limits: small))
        defer { graphics.gpu.stop() }
        #expect(graphics.highWindow == nil && graphics.gpu.capsets == [1, 2])
    }

    // A 3D driver without BLOB_ALIGNMENT places the GPU's memory on its own 4 KiB pages: Windows' always, so its VM maps
    // the guest's addresses in pages of that size, and a Linux guest's before 7.2, which its machine records. Any other
    // Linux VM, and one without the region, keeps the Mac's 16 KiB.
    @Test func gives4KiBPagesToWindowsAndToALinuxGuestWhoseDriverNeedsThem() throws {
        let linux = try #require(Self.graphics(makeRenderer: Self.direct3D))
        linux.gpu.stop()
        #expect(linux.granule == .sixteenKiB && linux.granule.bytes == 16384 && linux.gpu.limits == .standard)
        #expect(!linux.gpu.capsets.contains(GPUProtocol.Capset.direct3D))
        var needs = Self.spec()
        needs.fourKiBPages = true
        let small = try #require(Self.graphics(needs))
        small.gpu.stop()
        #expect(small.granule == .fourKiB && small.granule.bytes == 4096 && small.gpu.capsets == [1, 2, 4])
        let windows = try #require(Self.graphics(Self.spec(system: .windows), makeRenderer: Self.direct3D))
        windows.gpu.stop()
        #expect(windows.granule == .fourKiB && windows.gpu.limits == .windows)
        #expect(windows.gpu.capsets.contains(GPUProtocol.Capset.direct3D))
        let limits = HypervisorLimits(
            maximumCPUCount: 64, redistributorRegionSize: 256 * (128 << 10), defaultAddressBits: 33,
            maximumAddressBits: 33)
        let regionless = try #require(Self.graphics(needs, limits: limits))
        regionless.gpu.stop()
        #expect(regionless.highWindow == nil && regionless.granule == .sixteenKiB)
    }

    // The Windows 3D driver's desktop has no Direct3D device without capability set 7, and Windows then stops the GPU,
    // so a Windows guest keeps the 2D GPU and viogpudo where the set is missing: without DXMT, or without the region it
    // needs on a Mac whose guest addresses stop short of the window.
    @Test func keepsWindowsOnThe2DGPUWithoutDirect3D() {
        #expect(Self.graphics(Self.spec(system: .windows), makeRenderer: Self.venus) == nil)
        let small = HypervisorLimits(
            maximumCPUCount: 64, redistributorRegionSize: 256 * (128 << 10), defaultAddressBits: 33,
            maximumAddressBits: 33)
        #expect(Self.graphics(Self.spec(system: .windows), limits: small, makeRenderer: Self.direct3D) == nil)
    }

    // The Windows 3D driver aligns its surfaces' rows to 16 bytes, so a Mac whose Metal aligns a linear texture of
    // their formats to any other keeps such a guest on the 2D GPU, as does an engine that cannot ask. A Linux guest
    // asks Venus for each image's layout.
    @Test(arguments: [64, 8]) func refusesWindowsWhereLinearRowsDoNotAlignTo16Bytes(_ bytes: Int) throws {
        let other = FakeLinearTextureSupport(aligning: "R16G16B16A16 float", to: bytes)
        #expect(Self.graphics(Self.spec(system: .windows), linearTextures: other, makeRenderer: Self.direct3D) == nil)
        #expect(Self.graphics(Self.spec(system: .windows), linearTextures: nil, makeRenderer: Self.direct3D) == nil)
        #expect(
            AcceleratedGraphicsError.windowsSurfaces(other.alignments)
                == .windowsSurfaceRows(LinearTextureAlignment(format: "R16G16B16A16 float", bytes: bytes)))

        let windows = try #require(
            Self.graphics(Self.spec(system: .windows), makeRenderer: Self.direct3D), "16 bytes for every format")
        windows.gpu.stop()
        let unknown = try #require(
            Self.graphics(
                Self.spec(system: .windows), linearTextures: FakeLinearTextureSupport(alignments: []),
                makeRenderer: Self.direct3D),
            "no Metal GPU")
        unknown.gpu.stop()
        let linux = try #require(Self.graphics(linearTextures: other))
        linux.gpu.stop()
        let unasked = try #require(Self.graphics(linearTextures: nil))
        unasked.gpu.stop()
    }
}

// ADR-0193: the 64-bit PCI window of a machine with the accelerated GPU, after its RAM, in the guest's addresses, the
// device tree and the DSDT's _CRS; a machine without it keeps the layout it had.
@Suite struct HighPCIWindowTests {
    @Test func liesAfterRAMAlignedToItsSize() {
        #expect(MemoryMap.highPCIMemorySize == 8 << 30)
        #expect(MemoryMap.highPCIMemory(memorySize: 1 << 30) == (8 << 30)..<(16 << 30))
        #expect(MemoryMap.highPCIMemory(memorySize: 7 << 30) == (8 << 30)..<(16 << 30), "RAM ends at 8 GiB")
        #expect(MemoryMap.highPCIMemory(memorySize: 8 << 30) == (16 << 30)..<(24 << 30))
        for memory: UInt64 in [128 << 20, 3 << 30, 60 << 30, 200 << 30] {
            let window = MemoryMap.highPCIMemory(memorySize: memory)
            #expect(window.lowerBound >= MemoryMap.ram + memory && window.lowerBound % (8 << 30) == 0)
            #expect(window.lowerBound >= 1 << 32, "above 4 GiB")
        }
    }

    @Test func growsTheAddressSizeToHoldIt() throws {
        let mac = HypervisorLimitsTests.mac
        #expect(try mac.addressBits(cpuCount: 4, memorySize: 8 << 30, highWindow: (16 << 30)..<(24 << 30)) == 36)
        let window = MemoryMap.highPCIMemory(memorySize: 60 << 30)
        #expect(window.upperBound == 72 << 30)
        #expect(try mac.addressBits(cpuCount: 4, memorySize: 60 << 30, highWindow: window) == 37)
        #expect(try mac.addressBits(cpuCount: 4, memorySize: 60 << 30) == 36, "without it, the address space it had")
        #expect(mac.holds(window) && !mac.holds((1 << 40)..<((1 << 40) + (8 << 30))))
    }

    static func pciRanges(_ description: MachineDescription) throws -> [UInt32] {
        let node = try #require(description.deviceTree().children.first { $0.name == "pcie@10000000" })
        let ranges = try #require(node.properties.first { $0.name == "ranges" }).value
        return stride(from: 0, to: ranges.count, by: 4).map { offset in
            ranges[(ranges.startIndex + offset)..<(ranges.startIndex + offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
        }
    }

    static func description(window: Range<UInt64>?) -> MachineDescription {
        MachineDescription(
            cpuCount: 1, memorySize: 1 << 30, distributorSize: 0x1_0000,
            redistributorRegion: HypervisorLimitsTests.region,
            messageFrameSize: 0x1_0000, messageInterrupts: 96..<160, tpm: nil, highPCIMemory: window)
    }

    // Identity-mapped 64-bit memory, after the I/O and 32-bit windows: EDK2 puts every 64-bit BAR there.
    @Test func entersTheDeviceTreesRanges() throws {
        let plain = try Self.pciRanges(Self.description(window: nil))
        #expect(plain.count == 14)
        let ranges = try Self.pciRanges(Self.description(window: (8 << 30)..<(16 << 30)))
        #expect(Array(ranges.prefix(14)) == plain)
        #expect(Array(ranges.dropFirst(14)) == [0x0300_0000, 2, 0, 2, 0, 2, 0])
    }

    static func dsdt(window: Range<UInt64>?) throws -> Data {
        let files = ACPITables(
            cpuCount: 1, caches: [], redistributorRegion: HypervisorLimitsTests.region,
            messageInterrupts: 96..<160, tpm: nil, batterySerial: ACPITablesTests.serial, highPCIMemory: window
        ).files()
        return try #require(files.first { $0.name == ACPITables.tablesFile }).data
    }

    // QWordMemory (ResourceProducer, PosDecode, MinFixed, MaxFixed, NonCacheable, ReadWrite, 0, 0x200000000,
    // 0x3FFFFFFFF, 0, 0x200000000), as iasl compiles it, in PCI0's _CRS between the 32-bit window and the ports.
    @Test func entersThePCIRootsResources() throws {
        let descriptor = ACPITablesTests.compiled(
            """
            8A2B0000 0C010000 00000000 00000000 00000200 0000FFFF FFFF0300 00000000 00000000 00000000 00000200 0000
            """)
        let with = try Self.dsdt(window: (8 << 30)..<(16 << 30))
        #expect(with.firstRange(of: descriptor) != nil)
        let without = try Self.dsdt(window: nil)
        #expect(without.firstRange(of: descriptor.prefix(6)) == nil)
    }
}
