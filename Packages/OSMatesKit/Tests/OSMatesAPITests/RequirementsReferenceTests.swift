import Foundation
import OSMatesAPI
import OSMatesDomain
import Testing

// docs/reference/requirements.json, which osmates/docs checks requirements.md against (ADR-0214).
@Suite struct RequirementsReferenceTests {
    struct Published: Decodable {
        var deploymentTarget: String
        var templates: [APIDocument.TemplateRequirements]
    }

    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func published() throws -> Published {
        try JSONDecoder().decode(
            Published.self, from: Data(contentsOf: repository.appending(path: "docs/reference/requirements.json")))
    }

    @Test func listsEveryTemplateAsTheCatalogHasIt() throws {
        let published = try Self.published().templates

        #expect(published == MachineTemplate.catalog().map(APIDocument.TemplateRequirements.init))
        #expect(published.first { $0.id == "debian-13" }?.defaults.memorySize == 4 << 30)
    }

    @Test func namesTheDeploymentTarget() throws {
        let settings = try String(
            contentsOf: Self.repository.appending(path: "Configs/Shared.xcconfig"), encoding: .utf8)
        let target = try #require(
            settings.components(separatedBy: "\n").lazy.compactMap { line in
                line.wholeMatch(of: /MACOSX_DEPLOYMENT_TARGET *= *([0-9.]+)/).map { String($0.1) }
            }.first)

        #expect(try Self.published().deploymentTarget == target)
    }
}
