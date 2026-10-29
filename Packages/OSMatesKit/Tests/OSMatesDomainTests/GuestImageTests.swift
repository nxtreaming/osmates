import Foundation
import OSMatesDomain
import Testing

@Suite struct GuestImageTests {
    let sums = """
        bdf218f528a947df643238ed912086b9af4f6c0ec7a9f8f2624d0c527e834556caddeb8f9ccb9dc09205c7d5d87864c1935dc8b16274aee0e33c1bf28c42faa5  debian-13-genericcloud-arm64.json
        e5db094f06e3b60ccb747df6a136b72ad2c215c5fe6b810eb1f0219e022bdeb0533937a6259e17610988ecde466613817b7abeb8b9db3a45f0d316be4bdbaf39  debian-13-genericcloud-arm64.tar.xz
        9F86D081884C7D659A2FEAA0C55AD015A3BF4F1B2B0B822CD15D6C15B0F00A08 *ubuntu.img
        """

    // ADR-0106: the CLI, MCP and the welcome take it when no image is named.
    @Test func defaultImageIsInTheCatalog() throws {
        let image = try #require(GuestImage.catalog.first { $0.id == GuestImage.defaultID })
        #expect(image.id == "debian-13")
        let template = try #require(MachineTemplate.named(GuestImage.defaultID))
        #expect(template.system == .linux && template.source == .cloudImage && template.display == nil)
    }

    @Test func findsAFileInASHA512SUMSList() {
        let digest = FileDigest.find("debian-13-genericcloud-arm64.tar.xz", in: sums, algorithm: .sha512)
        #expect(
            digest?.description
                == "sha512:e5db094f06e3b60ccb747df6a136b72ad2c215c5fe6b810eb1f0219e022bdeb0533937a6259e17610988ecde466613817b7abeb8b9db3a45f0d316be4bdbaf39"
        )
    }

    @Test func readsBinaryModeLinesAndLowercasesTheDigest() {
        let digest = FileDigest.find("ubuntu.img", in: sums, algorithm: .sha256)
        #expect(digest?.hex == "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
    }

    @Test func readsBSDStyleLines() {
        let fedora = """
            # Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2: 528154624 bytes
            SHA256 (Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2) = 55c60a3b80d3616a08705afd0459e75fe9f03c54aba7a46e4002a41a72fa0d5b
            """
        #expect(
            FileDigest.find("Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2", in: fedora, algorithm: .sha256)?.hex
                == "55c60a3b80d3616a08705afd0459e75fe9f03c54aba7a46e4002a41a72fa0d5b")
        #expect(
            FileDigest.find("Fedora-Cloud-Base-Generic-44-1.7.aarch64.qcow2", in: fedora, algorithm: .sha512) == nil)
    }

    @Test func ignoresOtherFilesAndDigestsOfTheWrongLength() {
        #expect(FileDigest.find("debian-13-genericcloud-arm64.raw", in: sums, algorithm: .sha512) == nil)
        #expect(FileDigest.find("ubuntu.img", in: sums, algorithm: .sha512) == nil)
        #expect(FileDigest.find("debian-13-genericcloud-arm64.tar", in: sums, algorithm: .sha512) == nil)
    }
}
