import Foundation
import OSMatesDomain
import OSMatesSBOM
import Testing

@Suite struct AcknowledgmentsTests {
    static func fixture() throws -> Acknowledgments {
        try Acknowledgments(
            contentsOf: #require(Bundle.module.url(forResource: "Fixtures/Acknowledgments", withExtension: nil)))
    }

    static func component(_ name: String, in acknowledgments: Acknowledgments) throws -> Acknowledgments.Component {
        try #require(acknowledgments.components.first { $0.name == name })
    }

    @Test func listsThirdPartyComponentsOnly() throws {
        let names = Set(try Self.fixture().components.map(\.name))

        #expect(
            names == [
                "OpenSSL libcrypto", "Sparkle", "Microsoft Secure Boot objects", "WinFsp",
                "EDK2 (Debian trixie's qemu-efi-aarch64)", "serde",
            ])
    }

    @Test func usagesComeFromRelationships() throws {
        let acknowledgments = try Self.fixture()

        #expect(try Self.component("OpenSSL libcrypto", in: acknowledgments).usages == [.linkedIntoOSMates])
        #expect(try Self.component("Sparkle", in: acknowledgments).usages == [.loadedByOSMates])
        #expect(try Self.component("Microsoft Secure Boot objects", in: acknowledgments).usages == [.inOSMates])
        #expect(
            try Self.component("serde", in: acknowledgments).usages == [
                .linkedIntoAgent(.linux), .linkedIntoAgent(.windows),
            ])
        // OSMates carries WinFsp for the answer disc, which is where it goes.
        #expect(try Self.component("WinFsp", in: acknowledgments).usages == [.onAnswerDisc])
        #expect(
            try Self.component("EDK2 (Debian trixie's qemu-efi-aarch64)", in: acknowledgments).usages
                == [.downloadedOnFirstUse])
    }

    @Test func groupsComponentsIntoSections() throws {
        let groups = try Self.fixture().groups()

        #expect(groups.map(\.section) == [.osmates, .agents, .answerDisc, .downloaded])
        #expect(
            groups[0].components.map(\.name) == ["Microsoft Secure Boot objects", "OpenSSL libcrypto", "Sparkle"])
        #expect(groups[1].components.map(\.name) == ["serde"])
        #expect(groups[2].components.map(\.name) == ["WinFsp"])
        #expect(groups[3].components.map(\.name) == ["EDK2 (Debian trixie's qemu-efi-aarch64)"])
    }

    @Test func showsAComponentWithoutAVersion() throws {
        let edk2 = try Self.component("EDK2 (Debian trixie's qemu-efi-aarch64)", in: Self.fixture())

        #expect(edk2.version == nil)
        #expect(edk2.supplier == "Debian")
        #expect(edk2.license == "LicenseRef-edk2-debian")
        #expect(edk2.homepage == URL(string: "https://github.com/tianocore/edk2"))
        #expect(edk2.source == URL(string: "https://packages.debian.org/trixie/qemu-efi-aarch64"))
    }

    @Test func searchMatchesNameVersionLicenseAndCopyright() throws {
        let acknowledgments = try Self.fixture()
        let names = { (query: String) in acknowledgments.groups(matching: query).flatMap(\.components).map(\.name) }

        #expect(names("winfsp") == ["WinFsp"])
        #expect(names("3.5.9") == ["OpenSSL libcrypto"])
        #expect(names("zlib") == ["Sparkle"])
        #expect(names("ZISSIMOPOULOS") == ["WinFsp"])
        #expect(names("lesinski") == ["Sparkle"])
        #expect(names("nothing like it").isEmpty)
        #expect(names("  ").count == acknowledgments.components.count)
    }

    @Test func readsNoticesInUTF8AndLatin1() throws {
        let acknowledgments = try Self.fixture()

        let sparkle = try acknowledgments.notices(of: Self.component("Sparkle", in: acknowledgments))
        let edk2 = try acknowledgments.notices(
            of: Self.component("EDK2 (Debian trixie's qemu-efi-aarch64)", in: acknowledgments))
        let serde = try acknowledgments.notices(of: Self.component("serde", in: acknowledgments))

        #expect(sparkle.map(\.name) == ["LICENSE"])
        #expect(sparkle[0].text.contains("Kornel Lesiński"))
        #expect(edk2[0].text.contains("TianoCore © contributors"))
        #expect(serde.map(\.name) == ["LICENSE-APACHE", "LICENSE-MIT"])
    }

    @Test func reportsAMissingNoticeFile() throws {
        let acknowledgments = try Self.fixture()

        #expect(throws: AcknowledgmentsError.missingNotice("./secureboot_objects/License.txt")) {
            try acknowledgments.notices(of: Self.component("Microsoft Secure Boot objects", in: acknowledgments))
        }
    }

    @Test func refusesANoticeOutsideItsFolder() throws {
        let acknowledgments = try Self.fixture()
        var openSSL = try Self.component("OpenSSL libcrypto", in: acknowledgments)
        openSSL.notices = ["./../OSMates.spdx.json"]

        #expect(throws: AcknowledgmentsError.invalidNoticePath("./../OSMates.spdx.json")) {
            try acknowledgments.notices(of: openSSL)
        }
    }

    @Test func reportsAMissingDocument() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        #expect(throws: AcknowledgmentsError.missingDocument(folder.appending(path: "OSMates.spdx.json").path)) {
            try Acknowledgments(contentsOf: folder)
        }
    }
}
