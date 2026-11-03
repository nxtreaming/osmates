import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

@Suite struct DebianArchiveTests {
    @Test func findsTheDigestOfAnIndexInInRelease() throws {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/openpgp/debian-trixie-InRelease", withExtension: nil))
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)

        #expect(
            DebianArchive.digest(of: "main/binary-all/Packages.xz", inRelease: text)
                == FileDigest(
                    algorithm: .sha256, hex: "55bef3400f6614ac8bfdd05922310d9ff456e458d0bf9a0a201e6d9359144108"))
        #expect(DebianArchive.digest(of: "main/binary-none/Packages.xz", inRelease: text) == nil)
    }

    @Test func readsAPackageStanza() {
        let text = """
            Package: ovmf
            Version: 2025.02-8
            Filename: pool/main/e/edk2/ovmf_2025.02-8_all.deb
            SHA256: 00

            Package: qemu-efi-aarch64
            Source: edk2
            Version: 2025.02-8+deb13u1
            Description: UEFI firmware for 64-bit ARM virtual machines
             Multi-line description, which is not a field.
            Filename: pool/main/e/edk2/qemu-efi-aarch64_2025.02-8+deb13u1_all.deb
            SHA256: A00B2411A79C8AEAFD95A7C868AC3CD1AAB592F1AF9FFF965F02D81A625276ED

            """
        #expect(
            DebianArchive.package(named: "qemu-efi-aarch64", in: text)
                == DebianArchive.Package(
                    version: "2025.02-8+deb13u1",
                    filename: "pool/main/e/edk2/qemu-efi-aarch64_2025.02-8+deb13u1_all.deb",
                    digest: FileDigest(
                        algorithm: .sha256, hex: "a00b2411a79c8aeafd95a7c868ac3cd1aab592f1af9fff965f02d81a625276ed")))
        #expect(DebianArchive.package(named: "qemu-efi-arm", in: text) == nil)
    }

    func header(_ name: String, size: some CustomStringConvertible) -> Data {
        func field(_ text: String, _ width: Int) -> String {
            text.padding(toLength: width, withPad: " ", startingAt: 0)
        }
        return Data(
            (field(name, 16) + field("0", 12) + field("0", 6) + field("0", 6) + field("100644", 8)
                + field(size.description, 10) + "`\n").utf8)
    }

    @Test func findsAMemberOfAnArArchive() throws {
        var archive = Data("!<arch>\n".utf8)
        archive += header("debian-binary", size: 4) + Data("2.0\n".utf8)
        archive += header("control.tar.xz", size: 3) + Data("abc".utf8) + Data("\n".utf8)
        archive += header("data.tar.xz", size: 5) + Data("hello".utf8)
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-ar-\(UUID().uuidString)")
        try archive.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let handle = try FileHandle(forReadingFrom: file)
        let (offset, size) = try DebianArchive.member(named: "data.tar.xz", in: handle)
        try handle.seek(toOffset: offset)

        #expect(size == 5)
        #expect(try handle.read(upToCount: 5) == Data("hello".utf8))
        try handle.seek(toOffset: 0)
        #expect(throws: ImageError.memberMissing("control.tar.gz")) {
            try DebianArchive.member(named: "control.tar.gz", in: handle)
        }
    }

    @Test func readsAMemberSizeOfDigitsAlone() throws {
        for size in ["+5", "-0"] {
            let file = FileManager.default.temporaryDirectory.appending(path: "osmates-ar-\(UUID().uuidString)")
            try (Data("!<arch>\n".utf8) + header("data.tar.xz", size: size) + Data("hello".utf8)).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            #expect(throws: ImageError.invalidArchive("a malformed ar member header"), "\(size)") {
                try DebianArchive.member(named: "data.tar.xz", in: handle)
            }
        }
    }
}

// Downloads EDK2 from Debian's archive, about 5 MB, when OSMATES_VENDOR_IMAGES is set.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OSMATES_VENDOR_IMAGES"] != nil))
struct DebianFirmwareTests {
    @Test func fetchesAndVerifiesTheEDK2Package() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "osmates-firmware-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firmware = try await ImageCache(directory: directory, unpacker: .inThisProcess).firmware(.edk2)

        for file in [firmware.code, firmware.variables] {
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
            #expect(size == 64 << 20, "\(file.lastPathComponent)")
        }
        #expect(firmware.version.hasPrefix("2025"))
    }
}
