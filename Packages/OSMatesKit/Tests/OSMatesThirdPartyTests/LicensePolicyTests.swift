import Foundation
import OSMatesSBOM
import OSMatesThirdParty
import Testing

@Suite struct LicensePolicyTests {
    let policy = LicensePolicy.osmates

    static func document(
        _ license: String, _ relationship: SPDXDocument.RelationshipType, from element: String = OSMatesElement.app,
        texts: [String] = []
    ) -> SPDXDocument {
        let package = SPDXDocument.Package(
            spdxID: "SPDXRef-Component-it", name: "it", versionInfo: "1.0", licenseDeclared: license)
        let link: SPDXDocument.Relationship =
            relationship == .runtimeDependencyOf
            ? .init(package.spdxID, relationship, OSMatesElement.app) : .init(element, relationship, package.spdxID)
        return SPDXDocument(
            name: "test", namespace: "https://osmates.com/spdx/test",
            creationInfo: .init(created: Date(timeIntervalSince1970: 0), creators: ["Tool: osmates-sbom"]),
            packages: [.init(spdxID: OSMatesElement.app, name: "OSMates", licenseDeclared: "MIT"), package],
            files: [], relationships: [link],
            extractedLicenses: texts.map { .init(licenseId: $0, extractedText: "its terms") })
    }

    @Test func allowsMITOrApache() throws {
        try policy.check(Self.document("MIT OR Apache-2.0", .staticLink))
        try policy.check(Self.document("Apache-2.0 WITH Swift-exception", .staticLink))
        try policy.check(Self.document("MIT AND BSD-2-Clause AND Zlib", .dynamicLink))
        try policy.check(Self.document("MIT AND BSL-1.0", .staticLink))
    }

    @Test func allowsWhenOneSideOfOrIsAllowed() throws {
        try policy.check(Self.document("Unlicense OR MIT", .staticLink, from: OSMatesElement.agent(.linux)))
        try policy.check(
            Self.document(
                "Apache-2.0 WITH LLVM-exception AND (NCSA OR MIT)", .staticLink, from: OSMatesElement.agent(.windows)))
        #expect(!policy.allows(try LicenseExpression(parsing: "MIT AND GPL-3.0-only"), .linked))
    }

    @Test func refusesGPLForLinkedCode() {
        #expect(
            throws: ThirdPartyError.licenseOutsidePolicy(
                package: "it 1.0", expression: "GPL-3.0-only", relationship: "STATIC_LINK")
        ) {
            try policy.check(Self.document("GPL-3.0-only", .staticLink, from: OSMatesElement.agent(.linux)))
        }
    }

    // WinFsp's installer goes beside OSMates under plain GPLv3, an aggregate, never linked (ADR-0164 point 17).
    @Test func allowsGPLv3OnlyWhenContained() throws {
        try policy.check(Self.document("GPL-3.0-only", .contains))
        try policy.check(Self.document("GPL-3.0-only", .contains, from: OSMatesElement.answerDisc))
        for link in [SPDXDocument.RelationshipType.staticLink, .dynamicLink] {
            #expect(throws: ThirdPartyError.self) {
                try policy.check(Self.document("GPL-3.0-only", link))
            }
        }
    }

    // DXMT is a dynamic library apart that the render server loads, with its notice and its fork's commit as its
    // source (ADR-0087 point 5).
    @Test func allowsLGPLOnlyWhenLoaded() throws {
        try policy.check(Self.document("LGPL-2.1-or-later AND MIT AND Zlib", .dynamicLink))
        for link in [SPDXDocument.RelationshipType.staticLink, .contains] {
            #expect(throws: ThirdPartyError.self) {
                try policy.check(Self.document("LGPL-2.1-or-later", link))
            }
        }
        for license in ["LGPL-2.1-only", "LGPL-3.0-or-later", "GPL-3.0-only"] {
            #expect(
                throws: ThirdPartyError.licenseOutsidePolicy(
                    package: "it 1.0", expression: license, relationship: "DYNAMIC_LINK")
            ) {
                try policy.check(Self.document(license, .dynamicLink))
            }
        }
    }

    // glibc's start files, which the Linux agent's PipeWire helper links, under the exceptions their headers grant.
    @Test func allowsGlibcsStartFilesLinked() throws {
        try policy.check(
            Self.document(
                "LGPL-2.1-or-later WITH GCC-exception-2.0-note AND LGPL-2.1-or-later WITH GCC-exception-2.0",
                .staticLink))
        #expect(throws: ThirdPartyError.self) {
            try policy.check(Self.document("LGPL-3.0-or-later WITH GCC-exception-2.0", .staticLink))
        }
    }

    @Test func allowsLLVMsLegacyAndSupportTerms() throws {
        try policy.check(
            Self.document(
                "Apache-2.0 WITH LLVM-exception AND NCSA AND BSD-3-Clause AND ISC AND LicenseRef-Unicode-ConvertUTF",
                .dynamicLink, texts: ["LicenseRef-Unicode-ConvertUTF"]))
    }

    @Test func refusesWhatIsOutsideThePolicyWhenContained() {
        for element in [OSMatesElement.app, OSMatesElement.answerDisc] {
            for license in ["GPL-3.0-or-later", "AGPL-3.0-only", "LicenseRef-WinFsp", "LicenseRef-other"] {
                #expect(
                    throws: ThirdPartyError.licenseOutsidePolicy(
                        package: "it 1.0", expression: license, relationship: "CONTAINS")
                ) {
                    try policy.check(Self.document(license, .contains, from: element, texts: ["LicenseRef-other"]))
                }
            }
        }
    }

    // SPDX 2.3 annex D.2.
    @Test func matchesIdentifiersInAnyCase() throws {
        try policy.check(Self.document("mit OR apache-2.0", .staticLink))
        let exception = try LicenseExpression(parsing: "apache-2.0 WITH llvm-exception")

        #expect(policy.allows(exception, .linked))
        #expect(policy.canonical(exception) == .exception("Apache-2.0", "LLVM-exception"))
        #expect(
            policy.canonical(try LicenseExpression(parsing: "Unlicense OR mit"))
                == .any([.license("Unlicense"), .license("MIT")]))
    }

    @Test func doesNotCheckRuntimeDependencies() throws {
        try policy.check(
            Self.document("GPL-2.0-or-later", .runtimeDependencyOf))
        #expect(policy.allows(try LicenseExpression(parsing: "GPL-2.0-or-later"), .downloaded))
    }

    @Test func requiresTextForEveryLicenseRef() {
        #expect(throws: ThirdPartyError.licenseWithoutText(package: "it 1.0", license: "LicenseRef-libtpms-TCG")) {
            try policy.check(Self.document("BSD-3-Clause AND LicenseRef-libtpms-TCG", .staticLink))
        }
    }
}
