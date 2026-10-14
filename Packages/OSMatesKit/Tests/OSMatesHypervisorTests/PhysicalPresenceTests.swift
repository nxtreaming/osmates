import Testing

@testable import OSMatesHypervisor

// The region TPM0's AML reads and writes (ADR-0051).
@Suite struct PhysicalPresenceTests {
    let region = PhysicalPresence()

    @Test func keepsWhatTheGuestWritesLittleEndian() {
        #expect(region.base == 0x0C00_5000 && region.size == 0x400)
        #expect(region.read(at: 0x100, width: 4) == 0, "every operation reads as not implemented")
        region.write(0x17, at: 0x100, width: 1)
        region.write(0x1234_5678, at: 0x101, width: 4)
        #expect(region.read(at: 0x100, width: 1) == 0x17)
        #expect(region.read(at: 0x101, width: 4) == 0x1234_5678)
        #expect(region.read(at: 0x101, width: 2) == 0x5678)
        #expect(region.read(at: 0x100, width: 8) == 0x00_1234_5678_17)
        // MOVV, the memory overwrite request.
        region.write(1, at: 0x15A, width: 1)
        #expect(region.read(at: 0x158, width: 4) == 0x0001_0000)
    }

    @Test func ignoresAccessesOutsideTheRegion() {
        region.write(0xFFFF_FFFF, at: 0x3FF, width: 4)
        #expect(region.read(at: 0x3FF, width: 4) == 0)
        #expect(region.read(at: 0x3FC, width: 4) == 0)
        region.write(0xAB, at: 0x3FF, width: 1)
        #expect(region.read(at: 0x3FF, width: 1) == 0xAB)
        region.write(0xFF, at: 0x10, width: 3)
        #expect(region.read(at: 0x10, width: 1) == 0)
    }
}
