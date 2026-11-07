import Foundation
import OSMatesPresentation
import OSMatesSBOM
import Testing

// Help > Acknowledgments' model over an Acknowledgments folder written by the test (ADR-0087).
@MainActor
@Suite(.timeLimit(.minutes(1))) final class AcknowledgmentsModelTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "acknowledgments-\(UUID().uuidString)")
    static let openSSL = AcknowledgmentsModel.Notices.loaded(
        "SPDXRef-Component-openssl", [.init(name: "LICENSE.txt", text: "Apache License 2.0\n")])

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    init() throws {
        try FileManager.default.createDirectory(
            at: folder.appending(path: "openssl"), withIntermediateDirectories: true)
        try Data("Apache License 2.0\n".utf8).write(to: folder.appending(path: "openssl/LICENSE.txt"))
        let openSSL = SPDXDocument.File(
            spdxID: "SPDXRef-File-openssl-LICENSE.txt", fileName: "./openssl/LICENSE.txt", checksums: [])
        let sparkle = SPDXDocument.File(
            spdxID: "SPDXRef-File-sparkle-LICENSE", fileName: "./sparkle/LICENSE", checksums: [])
        let document = SPDXDocument(
            name: "OSMates 0.1.0", namespace: "https://osmates.com/spdx/test",
            creationInfo: .init(created: Date(timeIntervalSince1970: 0), creators: ["Tool: osmates-sbom"]),
            packages: [
                .init(spdxID: OSMatesElement.app, name: "OSMates", licenseDeclared: "MIT"),
                .init(
                    spdxID: "SPDXRef-Component-openssl", name: "OpenSSL libcrypto", versionInfo: "3.5.9",
                    licenseDeclared: "Apache-2.0"),
                .init(
                    spdxID: "SPDXRef-Component-sparkle", name: "Sparkle", versionInfo: "2.10.0",
                    licenseDeclared: "MIT", copyrightText: "Copyright (c) 2006-2013 Andy Matuschak"),
            ],
            files: [openSSL, sparkle],
            relationships: [
                .init(OSMatesElement.app, .staticLink, "SPDXRef-Component-openssl"),
                .init(OSMatesElement.app, .dynamicLink, "SPDXRef-Component-sparkle"),
                .init(openSSL.spdxID, .documentationOf, "SPDXRef-Component-openssl"),
                .init(sparkle.spdxID, .documentationOf, "SPDXRef-Component-sparkle"),
            ],
            extractedLicenses: [])
        try document.encoded().write(to: folder.appending(path: Acknowledgments.documentName))
    }

    @Test func loadsTheAppsDocument() {
        let model = AcknowledgmentsModel(folder: folder)

        model.load()

        #expect(model.problem == nil)
        #expect(model.groups.map(\.section) == [.osmates])
        #expect(model.groups.first?.components.map(\.name) == ["OpenSSL libcrypto", "Sparkle"])
    }

    @Test func reportsAnAppWithoutAcknowledgments() {
        let missing = folder.appending(path: "nowhere")
        let model = AcknowledgmentsModel(folder: missing)

        model.load()

        #expect(model.problem == .missingDocument(missing.appending(path: Acknowledgments.documentName).path))
        #expect(model.groups.isEmpty)
    }

    @Test func showsTheSelectionOnlyWhileTheSearchFindsIt() {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        model.selection = "SPDXRef-Component-openssl"

        model.query = "sparkle"
        #expect(model.selected == nil)
        #expect(model.groups.flatMap(\.components).map(\.name) == ["Sparkle"])

        model.query = "OPENSSL"
        #expect(model.selected?.name == "OpenSSL libcrypto")
    }

    // Each word in the name, version, license or copyright, in any order, as Finder compares them (design 3.1).
    @Test func searchesWordByWord() {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        let names = { (query: String) in
            model.query = query
            return model.groups.flatMap(\.components).map(\.name)
        }

        #expect(names("OPENSSL") == ["OpenSSL libcrypto"])
        #expect(names("3.5.9 apache") == ["OpenSSL libcrypto"])
        #expect(names("libcrypto openssl") == ["OpenSSL libcrypto"])
        #expect(names("spärkle mit") == ["Sparkle"])
        #expect(names("andy") == ["Sparkle"])
        #expect(names("sparkle apache").isEmpty)
        #expect(names("  ") == ["OpenSSL libcrypto", "Sparkle"])
    }

    @Test func loadsTheSelectedComponentsNotices() async {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        model.selection = "SPDXRef-Component-openssl"

        await model.loadNotices()

        #expect(model.notices == Self.openSSL)
    }

    @Test func anotherSelectionDropsTheLastNotices() async {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        model.selection = "SPDXRef-Component-openssl"
        await model.loadNotices()

        model.selection = "SPDXRef-Component-sparkle"

        #expect(model.notices == .loading)
    }

    @Test func theSelectionsNoticesWinOverAnEarlierLoad() async {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        model.selection = "SPDXRef-Component-openssl"
        await model.loadNotices()
        model.selection = "SPDXRef-Component-sparkle"
        let earlier = Task { await model.loadNotices() }
        await Task.yield()

        model.selection = "SPDXRef-Component-openssl"
        await model.loadNotices()
        await earlier.value

        #expect(model.notices == Self.openSSL)
    }

    @Test func reportsAMissingNotice() async {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        model.selection = "SPDXRef-Component-sparkle"

        await model.loadNotices()

        #expect(model.notices == .failed(.missingNotice("./sparkle/LICENSE")))
    }

    @Test func hasNoNoticesWithoutASelection() async {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()

        await model.loadNotices()

        #expect(model.notices == .none)
    }
}
