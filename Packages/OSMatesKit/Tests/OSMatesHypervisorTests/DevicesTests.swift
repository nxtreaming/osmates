import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite struct DeviceTreeTests {
    func field(_ data: Data, _ index: Int) -> UInt32 {
        data[index * 4..<index * 4 + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    @Test func writesAVersion17BlobWithItsBlocksInPlace() {
        let root = DeviceTreeNode("")
        root.set("#address-cells", cells: [2])
        root.child("chosen").set("stdout-path", string: "/pl011@9000000")
        root.child("memory@40000000").set("#address-cells", cells: [2])

        let blob = root.encoded()

        #expect(field(blob, 0) == 0xD00D_FEED)
        #expect(Int(field(blob, 1)) == blob.count)
        #expect(field(blob, 5) == 17 && field(blob, 6) == 16)
        let structure = Int(field(blob, 2))
        let strings = Int(field(blob, 3))
        #expect(field(blob.subdata(in: structure..<structure + 4), 0) == 1)
        // A property name used twice is stored once.
        let names = String(decoding: blob[strings...], as: UTF8.self)
        #expect(names.components(separatedBy: "#address-cells").count == 2)
        #expect(field(blob.subdata(in: strings - 4..<strings), 0) == 9)
    }
}

@Suite struct PL011Tests {
    @Test func sendsOutputAndQueuesInput() {
        let written = Mutex<[UInt8]>([])
        let uart = PL011(base: 0x0900_0000) { byte in written.withLock { $0.append(byte) } }

        uart.write(UInt64(UInt8(ascii: "A")), at: 0, width: 4)
        #expect(written.withLock { $0 } == [UInt8(ascii: "A")])
        #expect(uart.read(at: 0x18, width: 4) & 0x10 != 0)

        uart.receive([0x0D])
        #expect(uart.read(at: 0x18, width: 4) & 0x10 == 0)
        #expect(uart.read(at: 0, width: 4) == 0x0D)
        #expect(uart.read(at: 0xFE0, width: 4) == 0x11)
    }
}

@Suite struct FlashTests {
    let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(Flash.blockSize) * 2, alignment: 16)
    let flash: Flash

    init() {
        memory.initializeMemory(as: UInt8.self, repeating: 0xAB, count: Int(Flash.blockSize) * 2)
        flash = Flash(base: 0x0400_0000, memory: memory, size: Flash.blockSize * 2, writable: true)
    }

    // Commands go to both chips at once, as EDK2 sends them.
    func command(_ value: UInt64, at offset: UInt64 = 0) {
        flash.write(value << 16 | value, at: offset, width: 4)
    }

    @Test func erasesABlockAndReportsReady() {
        command(0x20, at: Flash.blockSize + 8)
        command(0xD0, at: Flash.blockSize + 8)

        #expect(flash.read(at: 0, width: 4) == 0x0080_0080)
        command(0xFF)
        #expect(flash.read(at: Flash.blockSize, width: 4) == 0xFFFF_FFFF)
        #expect(flash.read(at: 0, width: 4) == 0xABAB_ABAB)
    }

    @Test func programsWordsAndBuffers() {
        command(0x40)
        flash.write(0x1234_5678, at: 16, width: 4)
        command(0xE8, at: 32)
        flash.write(1, at: 32, width: 4)
        flash.write(0xAAAA_AAAA, at: 32, width: 4)
        flash.write(0xBBBB_BBBB, at: 36, width: 4)
        command(0xD0, at: 32)
        command(0xFF)

        #expect(flash.read(at: 16, width: 4) == 0x1234_5678)
        #expect(flash.read(at: 32, width: 8) == 0xBBBB_BBBB_AAAA_AAAA)
    }

    @Test func ignoresWritesToReadOnlyFlash() {
        let code = Flash(base: 0, memory: memory, size: Flash.blockSize, writable: false)
        code.write(0x0020_0020, at: 0, width: 4)
        code.write(0x00D0_00D0, at: 0, width: 4)
        #expect(code.read(at: 0, width: 4) == 0xABAB_ABAB)
    }
}
