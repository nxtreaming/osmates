import AppKit
import Foundation
import OSMatesInterface
import OSMatesPresentation
import OSMatesSBOM
import OSMatesTesting
import SwiftUI
import Testing

// Help > Acknowledgments over an SPDX document the test writes. The menu bar extra is an NSMenu, which draws only on
// screen: its items per state are in the part's owner checks. The window's title bar and the search field's place in
// it do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MenuBarScreenshots {
    let screenshots = Screenshots()

    @Test func acknowledgments() async throws {
        let fixture = try AcknowledgmentsFixture()
        defer { fixture.remove() }
        let shots = LibraryShots(screenshots: screenshots, surface: "acknowledgments")

        let list = fixture.model()
        try await expect(list, "list", shots)

        let notice = fixture.model()
        notice.selection = AcknowledgmentsFixture.winFsp
        await notice.loadNotices()
        try #require(notice.selected?.name == "WinFsp")
        try await expect(notice, "notice", shots)

        let search = fixture.model()
        search.query = "no such component"
        try await expect(search, "no-results", shots)

        // A neutral path, which no Mac that draws this has.
        let missing = AcknowledgmentsModel(
            folder: URL(filePath: "/Users/alex/Applications/OSMates.app/Contents/Resources/Acknowledgments"))
        missing.load()
        try #require(missing.problem != nil)
        try await expect(missing, "unavailable", shots)
    }

    private func expect(_ model: AcknowledgmentsModel, _ state: String, _ shots: LibraryShots) async throws {
        let view = AcknowledgmentsView(model: model)
        try await shots.expect(view, state, size: AcknowledgmentsView.idealSize)
        try await shots.expect(view, state, small: true, size: AcknowledgmentsView.minimumSize)
    }
}

// What the app's bundle carries, cut to a component of each section, with WinFsp's notice.
struct AcknowledgmentsFixture {
    static let winFsp = "SPDXRef-Component-winfsp"
    static let notice = """
        WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos

        This program is free software: you can redistribute it and/or modify it under the terms of the GNU General \
        Public License version 3 as published by the Free Software Foundation.

        As a special exception to GPLv3, Bill Zissimopoulos grants additional permissions to Free/Libre and Open \
        Source Software that interfaces with WinFsp.
        """

    let folder = FileManager.default.temporaryDirectory.appending(path: "acknowledgments-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(
            at: folder.appending(path: "winfsp"), withIntermediateDirectories: true)
        try Data(Self.notice.utf8).write(to: folder.appending(path: "winfsp/License.txt"))
        let license = SPDXDocument.File(
            spdxID: "SPDXRef-File-winfsp-License.txt", fileName: "./winfsp/License.txt", checksums: [])
        let packages: [SPDXDocument.Package] = [
            .init(spdxID: OSMatesElement.app, name: "OSMates", licenseDeclared: "MIT"),
            .init(spdxID: OSMatesElement.agent(.windows), name: "OSMates Agent", licenseDeclared: "MIT"),
            .init(spdxID: OSMatesElement.answerDisc, name: "Windows Answer Disc"),
            .init(
                spdxID: "SPDXRef-Component-openssl", name: "OpenSSL libcrypto", versionInfo: "3.5.9",
                downloadLocation: "https://github.com/openssl/openssl", homepage: "https://www.openssl.org",
                licenseDeclared: "Apache-2.0", copyrightText: "Copyright (c) 1998-2025 The OpenSSL Project Authors"),
            .init(
                spdxID: "SPDXRef-Component-libtpms", name: "libtpms", versionInfo: "0.10.1",
                downloadLocation: "https://github.com/stefanberger/libtpms", licenseDeclared: "BSD-3-Clause"),
            .init(
                spdxID: "SPDXRef-Component-sparkle", name: "Sparkle", versionInfo: "2.10.1",
                downloadLocation: "https://github.com/sparkle-project/Sparkle", homepage: "https://sparkle-project.org",
                licenseDeclared: "MIT"),
            .init(
                spdxID: "SPDXRef-Component-rust-std", name: "Rust standard library", versionInfo: "1.92.0",
                homepage: "https://www.rust-lang.org", licenseDeclared: "MIT OR Apache-2.0"),
            .init(
                spdxID: Self.winFsp, name: "WinFsp", versionInfo: "2.1.25156",
                downloadLocation: "https://github.com/winfsp/winfsp", homepage: "https://github.com/winfsp/winfsp",
                licenseDeclared: "GPL-3.0-only WITH LicenseRef-WinFsp-FLOSS-exception",
                copyrightText: "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos"),
            .init(
                spdxID: "SPDXRef-Component-virtio-win", name: "virtio-win", versionInfo: "0.1.271",
                downloadLocation: "https://github.com/virtio-win/kvm-guest-drivers-windows",
                licenseDeclared: "BSD-3-Clause"),
            .init(
                spdxID: "SPDXRef-Component-edk2", name: "EDK II firmware", supplier: "Organization: TianoCore",
                homepage: "https://github.com/tianocore/edk2", licenseDeclared: "BSD-2-Clause-Patent"),
        ]
        let document = SPDXDocument(
            name: "OSMates 0.1.0", namespace: "https://osmates.com/spdx/screenshots",
            creationInfo: .init(created: Date(timeIntervalSince1970: 0), creators: ["Tool: osmates-sbom"]),
            packages: packages, files: [license],
            relationships: [
                .init(OSMatesElement.app, .staticLink, "SPDXRef-Component-openssl"),
                .init(OSMatesElement.app, .staticLink, "SPDXRef-Component-libtpms"),
                .init(OSMatesElement.app, .dynamicLink, "SPDXRef-Component-sparkle"),
                .init(OSMatesElement.agent(.windows), .staticLink, "SPDXRef-Component-rust-std"),
                .init(OSMatesElement.answerDisc, .contains, Self.winFsp),
                .init(OSMatesElement.answerDisc, .contains, "SPDXRef-Component-virtio-win"),
                .init("SPDXRef-Component-edk2", .runtimeDependencyOf, OSMatesElement.app),
                .init(license.spdxID, .documentationOf, Self.winFsp),
            ],
            extractedLicenses: [])
        try document.encoded().write(to: folder.appending(path: Acknowledgments.documentName))
    }

    @MainActor
    func model() -> AcknowledgmentsModel {
        let model = AcknowledgmentsModel(folder: folder)
        model.load()
        return model
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}
