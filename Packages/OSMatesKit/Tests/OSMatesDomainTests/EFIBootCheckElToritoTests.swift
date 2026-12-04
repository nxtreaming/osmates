import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// An ISO's firmware finds its loader in the El Torito boot image before any MBR, as Debian's, Fedora's and Kali's do.
extension EFIBootCheckTests {
    static let catalogLBA = 19
    static let imageLBA = 20

    // Volume descriptors from sector 16, the catalog in sector 19 and the boot image from sector 20, of 2048 bytes.
    func iso(image: Data, count: UInt16? = nil, mbrFromZero: Bool = false, breakChecksum: Bool = false) -> Data {
        let size = 24 << 20
        var disk = Data(count: size)
        func put(_ bytes: [UInt8], at offset: Int) {
            disk.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
        func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let primary = 16 * 2048
        put([1] + Array("CD001".utf8) + [1], at: primary)
        put(le32(size / 2048), at: primary + 80)
        let record = 17 * 2048
        put([0] + Array("CD001".utf8) + [1] + Array("EL TORITO SPECIFICATION".utf8), at: record)
        put(le32(Self.catalogLBA), at: record + 0x47)
        put([0xFF] + Array("CD001".utf8) + [1], at: 18 * 2048)
        var validation = [UInt8](repeating: 0, count: 32)
        validation[0] = 1
        validation[1] = 0xEF
        validation[30] = 0x55
        validation[31] = 0xAA
        let sum = stride(from: 0, to: 32, by: 2).reduce(UInt16(0)) {
            $0 &+ (UInt16(validation[$1]) | UInt16(validation[$1 + 1]) << 8)
        }
        let check = breakChecksum ? 1 : (0 &- sum)
        validation[28] = UInt8(check & 0xFF)
        validation[29] = UInt8(check >> 8)
        put(validation, at: Self.catalogLBA * 2048)
        let sectors = count ?? UInt16(image.count / 512)
        put(
            [0x88, 0, 0, 0, 0, 0, UInt8(sectors & 0xFF), UInt8(sectors >> 8)] + le32(Self.imageLBA),
            at: Self.catalogLBA * 2048 + 32)
        disk.replaceSubrange(Self.imageLBA * 2048..<Self.imageLBA * 2048 + image.count, with: image)
        if mbrFromZero {
            // isohybrid's record of the whole disc from sector 0, which the check's MBR reading refuses.
            put([0, 0, 0, 0, 0x83, 0, 0, 0] + le32(0) + le32(size / 512), at: 446)
            put([0x55, 0xAA], at: 510)
        }
        return disk
    }

    func bootImage() -> Data {
        SyntheticDisk.fat(sectors: 4 << 11, kind: .fat12, files: [SyntheticDisk.arm64Loader]).bytes
    }

    @Test func findsTheLoaderInAnISOsElToritoBootImage() throws {
        let found = try boot(iso(image: bootImage()))
        #expect(found.description == "\\EFI\\BOOT\\BOOTAA64.EFI on El Torito boot entry 1")
        #expect(found.partition == nil && found.firstLBA == UInt64(Self.imageLBA * 4))
        #expect(found.sectors == UInt64(bootImage().count / 512 * 4), "the count read as 2048-byte sectors")
    }

    @Test func readsElToritoBeforeAnIsohybridMBRFromSectorZero() throws {
        #expect(try check(iso(image: bootImage(), mbrFromZero: true)).hasSuffix("El Torito boot entry 1"))
    }

    // A count under 2 makes the image run to the volume's end.
    @Test func takesABootImageWithoutACount() throws {
        #expect(try check(iso(image: bootImage(), count: 0)).hasSuffix("El Torito boot entry 1"))
    }

    @Test func ignoresACatalogWhoseValidationEntryDoesNotSum() {
        #expect(throws: DiskImageProblem.noPartitionTable) { try check(iso(image: bootImage(), breakChecksum: true)) }
    }

    @Test func namesAnISOWhoseBootImageHasNoArm64Loader() {
        let image = SyntheticDisk.fat(sectors: 4 << 11, kind: .fat12, files: []).bytes
        #expect(throws: DiskImageProblem.noLoader) { try check(iso(image: image)) }
    }
}
