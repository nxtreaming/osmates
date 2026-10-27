import Foundation
import Testing

@testable import OSMatesDomain

// Formats are told by content, never by name, and each refused one says what it is and the fix (ADR-0090).
@Suite struct DiskImageFormatTests {
    static let size: UInt64 = 64 << 20

    func head(_ magic: [UInt8], at offset: Int = 0) -> Data {
        var head = Data(count: DiskImageFormat.headLength)
        head.replaceSubrange(offset..<offset + magic.count, with: magic)
        return head
    }

    func detect(_ head: Data, tail: Data = Data(count: 512), size: UInt64 = size) throws -> DiskImageFormat {
        try DiskImageFormat.detect(head: head, tail: tail, size: size)
    }

    @Test func tellsTheFormatsItReads() throws {
        #expect(try detect(head([0x51, 0x46, 0x49, 0xFB])) == .qcow2)
        #expect(try detect(head(Array("shdw".utf8))) == .asif)
        #expect(try detect(head([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])) == .xz)
        #expect(try detect(Data(count: DiskImageFormat.headLength)) == .raw)
    }

    @Test(
        arguments: [
            ([UInt8](arrayLiteral: 0x1F, 0x8B), DiskImageProblem.gzip),
            ([0x28, 0xB5, 0x2F, 0xFD], .zstd),
            (Array("BZh9".utf8), .bzip2),
            (Array("KDMV".utf8), .vmdk),
            (Array("# Disk DescriptorFile".utf8), .vmdk),
            (Array("vhdxfile".utf8), .vhdx),
            (Array("conectix".utf8), .vhd),
            (Array("encrcdsa".utf8), .encryptedAppleImage),
        ])
    func refusesOtherFormatsWithTheirFix(magic: [UInt8], problem: DiskImageProblem) {
        #expect(throws: problem) { try detect(head(magic)) }
        #expect(!problem.description.isEmpty)
    }

    @Test func findsFootersInTheTail() {
        var tail = Data(count: 512)
        tail.replaceSubrange(0..<8, with: Data("conectix".utf8))
        #expect(throws: DiskImageProblem.vhd) { try detect(Data(count: DiskImageFormat.headLength), tail: tail) }
        tail.replaceSubrange(0..<8, with: Data("koly\0\0\0\u{4}".utf8))
        #expect(throws: DiskImageProblem.udif) { try detect(Data(count: DiskImageFormat.headLength), tail: tail) }
    }

    @Test func namesAnISOAnInstallerDisc() {
        #expect(throws: DiskImageProblem.installerDisc) { try detect(head(Array("CD001".utf8), at: 0x8001)) }
        #expect(DiskImageProblem.installerDisc.description.contains("installer"))
    }

    @Test func takesRawOnlyInWholeBlocksOfAMebibyteOrMore() {
        let zeros = Data(count: DiskImageFormat.headLength)
        #expect(throws: DiskImageProblem.rawSize((1 << 20) + 1)) { try detect(zeros, size: (1 << 20) + 1) }
        #expect(throws: DiskImageProblem.rawSize(512 * 1024)) { try detect(zeros, size: 512 * 1024) }
        #expect(throws: DiskImageProblem.tooLarge((2048 << 30) + 512)) { try detect(zeros, size: (2048 << 30) + 512) }
    }

    @Test func refusalsNameTheFix() {
        #expect(DiskImageProblem.qcow2Zstd.description.contains("compression_type=zlib"))
        #expect(DiskImageProblem.qcow2Corrupt.description.contains("qemu-img check -r all"))
        #expect(DiskImageProblem.x86Only.description.contains("BOOTX64.EFI"))
        #expect(DiskImageProblem.encryptedAppleImage.description.contains("diskutil image create from"))
    }
}
