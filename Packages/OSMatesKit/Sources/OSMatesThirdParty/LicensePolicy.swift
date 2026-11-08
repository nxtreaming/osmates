import Foundation
import OSMatesSBOM

// What every build holds its SPDX document to; a downloaded component is not checked (ADR-0087).
public struct LicensePolicy: Sendable {
    public enum Carriage: Sendable {
        case linked
        case contained
        case downloaded
    }

    // A license identifier, or "<identifier> WITH <exception>".
    public var linkable: Set<String>
    public var containedOnly: Set<String>

    public init(linkable: Set<String>, containedOnly: Set<String>) {
        self.linkable = linkable
        self.containedOnly = containedOnly
    }

    public static let osmates = LicensePolicy(
        linkable: [
            "MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "BSD-2-Clause-Patent", "ISC", "Zlib", "Unicode-3.0",
            "Apache-2.0 WITH LLVM-exception", "Apache-2.0 WITH Swift-exception", "LicenseRef-libtpms-TCG",
            "LicenseRef-mingw-w64-runtime", "BSL-1.0",
        ],
        // WinFsp's exception lets an MIT program hand on its unmodified installer, never link it.
        containedOnly: ["LicenseRef-WinFsp"])

    public func allows(_ expression: LicenseExpression, _ carriage: Carriage) -> Bool {
        switch expression {
        case .license, .exception:
            let term = canonical(expression).description
            return switch carriage {
            case .linked: linkable.contains(term)
            case .contained: linkable.contains(term) || containedOnly.contains(term)
            case .downloaded: true
            }
        case .all(let terms): return terms.allSatisfy { allows($0, carriage) }
        case .any(let terms): return terms.contains { allows($0, carriage) }
        }
    }

    // SPDX 2.3 annex D.2 matches identifiers in any case; a term the policy names takes the policy's spelling.
    public func canonical(_ expression: LicenseExpression) -> LicenseExpression {
        switch expression {
        case .license, .exception:
            let term = expression.description.lowercased()
            guard let spelling = linkable.union(containedOnly).first(where: { $0.lowercased() == term }),
                let known = try? LicenseExpression(parsing: spelling)
            else { return expression }
            return known
        case .all(let terms): return .all(terms.map(canonical))
        case .any(let terms): return .any(terms.map(canonical))
        }
    }

    // Every package a link or a CONTAINS reaches, and the text of every LicenseRef.
    public func check(_ document: SPDXDocument) throws {
        let packages = Dictionary(document.packages.map { ($0.spdxID, $0) }, uniquingKeysWith: { first, _ in first })
        for relationship in document.relationships {
            let carriage: Carriage
            switch relationship.relationshipType {
            case .staticLink, .dynamicLink: carriage = .linked
            case .contains: carriage = .contained
            default: continue
            }
            guard let package = packages[relationship.relatedSpdxElement] else { continue }
            let declared = package.licenseDeclared ?? SPDXDocument.noAssertion
            let refused = ThirdPartyError.licenseOutsidePolicy(
                package: Self.label(package), expression: declared,
                relationship: relationship.relationshipType.rawValue)
            guard let expression = try? LicenseExpression(parsing: declared), allows(expression, carriage) else {
                throw refused
            }
        }
        let texts = Set(document.hasExtractedLicensingInfos.filter { !$0.extractedText.isEmpty }.map(\.licenseId))
        for package in document.packages {
            guard let declared = package.licenseDeclared, let expression = try? LicenseExpression(parsing: declared)
            else { continue }
            if let missing = expression.licenseReferences.subtracting(texts).sorted().first {
                throw ThirdPartyError.licenseWithoutText(package: Self.label(package), license: missing)
            }
        }
    }

    static func label(_ package: SPDXDocument.Package) -> String {
        [package.name, package.versionInfo].compactMap(\.self).joined(separator: " ")
    }
}
