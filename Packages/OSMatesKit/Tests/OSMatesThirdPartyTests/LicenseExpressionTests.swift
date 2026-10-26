import OSMatesThirdParty
import Testing

@Suite struct LicenseExpressionTests {
    @Test func parsesAndOrWithAndParentheses() throws {
        let std = try LicenseExpression(parsing: "(MIT OR Apache-2.0) AND Unicode-3.0")
        let libunwind = try LicenseExpression(parsing: "Apache-2.0 WITH LLVM-exception AND (NCSA OR MIT)")

        #expect(std == .all([.any([.license("MIT"), .license("Apache-2.0")]), .license("Unicode-3.0")]))
        #expect(
            libunwind
                == .all([.exception("Apache-2.0", "LLVM-exception"), .any([.license("NCSA"), .license("MIT")])]))
        #expect(std.description == "(MIT OR Apache-2.0) AND Unicode-3.0")
        #expect(libunwind.description == "Apache-2.0 WITH LLVM-exception AND (NCSA OR MIT)")
        #expect(
            try LicenseExpression(parsing: "MIT OR Apache-2.0 AND Zlib")
                == .any([.license("MIT"), .all([.license("Apache-2.0"), .license("Zlib")])]))
        #expect(try LicenseExpression(parsing: "GPL-2.0+").description == "GPL-2.0+")
    }

    @Test func normalizesCargoSlashes() throws {
        #expect(try LicenseExpression(cargo: "MIT/Apache-2.0").description == "MIT OR Apache-2.0")
        #expect(try LicenseExpression(cargo: "MIT OR Apache-2.0").description == "MIT OR Apache-2.0")
    }

    @Test func listsLicenseRefs() throws {
        let libtpms = try LicenseExpression(parsing: "BSD-3-Clause AND LicenseRef-libtpms-TCG")

        #expect(libtpms.licenseReferences == ["LicenseRef-libtpms-TCG"])
        #expect(try LicenseExpression(parsing: "MIT OR Apache-2.0").licenseReferences.isEmpty)
    }

    @Test(arguments: [
        "MIT OR", "AND MIT", "(MIT OR Apache-2.0", "MIT)", "Apache-2.0 WITH", "Apache-2.0 WITH AND", "",
        "MIT Apache-2.0", "M!T",
    ])
    func rejectsMalformedExpressions(_ text: String) {
        #expect(throws: ThirdPartyError.self) {
            try LicenseExpression(parsing: text)
        }
    }
}
