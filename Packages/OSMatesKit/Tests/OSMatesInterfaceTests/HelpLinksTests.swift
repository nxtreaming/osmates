import Foundation
import OSMatesInterface
import Testing

// The README and the issue chooser name the pages Help opens (ADR-0229 point 7).
@Suite struct HelpLinksTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../..").standardizedFileURL

    static func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appending(path: path), encoding: .utf8)
    }

    @Test func theReadmeLinksWhyOSMatesAndQuestions() throws {
        let readme = try Self.text("README.md")

        #expect(readme.contains("](\(HelpLinks.whyOSMates.absoluteString))"))
        #expect(readme.contains("](\(HelpLinks.questions.absoluteString))"))
    }

    @Test func theIssueChooserLinksQuestions() throws {
        let chooser = try Self.text(".github/ISSUE_TEMPLATE/config.yml")

        #expect(chooser.contains("url: \(HelpLinks.questions.absoluteString)\n"))
    }
}
