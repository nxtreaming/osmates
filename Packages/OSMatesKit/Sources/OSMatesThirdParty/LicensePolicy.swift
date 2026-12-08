import Foundation
import OSMatesSBOM

// What every build holds its SPDX document to; a downloaded component is not checked (ADR-0087).
public struct LicensePolicy: Sendable {
    public enum Carriage: Sendable {
        case linked
        case loaded
        case contained
        case downloaded
    }

    // A license identifier, or "<identifier> WITH <exception>".
    public var linkable: Set<String>
    public var loadedOnly: Set<String>
    public var containedOnly: Set<String>

    public init(linkable: Set<String>, loadedOnly: Set<String>, containedOnly: Set<String>) {
        self.linkable = linkable
        self.loadedOnly = loadedOnly
        self.containedOnly = containedOnly
    }

    // glibc's start files are LGPL with an exception that allows linking them without restriction, which the Linux
    // agent's PipeWire helper does (ADR-0246).
    public static let osmates = LicensePolicy(
        linkable: [
            "MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "BSD-2-Clause-Patent", "ISC", "Zlib", "Unicode-3.0",
            "NCSA", "Apache-2.0 WITH LLVM-exception", "Apache-2.0 WITH Swift-exception", "LicenseRef-libtpms-TCG",
            "LicenseRef-mingw-w64-runtime", "LicenseRef-Unicode-ConvertUTF", "BSL-1.0",
            "LGPL-2.1-or-later WITH GCC-exception-2.0", "LGPL-2.1-or-later WITH GCC-exception-2.0-note",
        ],
        // A dynamic library apart, which OSMates loads and never links, with its notice and its fork's commit as its
        // source: DXMT (ADR-0087 point 5).
        loadedOnly: ["LGPL-2.1-or-later"],
        // An unmodified program handed on beside OSMates, never linked, with its source beside each release: WinFsp's
        // installer (ADR-0164 point 17).
        containedOnly: ["GPL-3.0-only"])

    public func allows(_ expression: LicenseExpression, _ carriage: Carriage) -> Bool {
        switch expression {
        case .license, .exception:
            let term = canonical(expression).description
            return switch carriage {
            case .linked: linkable.contains(term)
            case .loaded: linkable.contains(term) || loadedOnly.contains(term)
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
            let named = linkable.union(loadedOnly).union(containedOnly)
            guard let spelling = named.first(where: { $0.lowercased() == term }),
                let known = try? LicenseExpression(parsing: spelling)
            else { return expression }
            return known
        case .all(let terms): return .all(terms.map(canonical))
        case .any(let terms): return .any(terms.map(canonical))
        }
    }

    // Every package a link or a CONTAINS reaches, and the text of every LicenseRef. The app's own license, which its
    // disk image contains, is OSMates' choice, not a component's (ADR-0164 point 17).
    public func check(_ document: SPDXDocument) throws {
        let packages = Dictionary(document.packages.map { ($0.spdxID, $0) }, uniquingKeysWith: { first, _ in first })
        for relationship in document.relationships where relationship.relatedSpdxElement != OSMatesElement.app {
            let carriage: Carriage
            switch relationship.relationshipType {
            case .staticLink: carriage = .linked
            case .dynamicLink: carriage = .loaded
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
