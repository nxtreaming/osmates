import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// ADR-0197: `template repositories` and `template list --remote` say whose repositories they are, what the
// organization requires, and each image's tag, digest, publisher and signature.
@Suite struct TemplateTextTests {
    static let digest = "sha256:" + String(repeating: "ab", count: 32)

    static func image(_ tag: String, signature: ImageSignatureStatus? = nil, template: String? = nil)
        -> OrganizationImage
    {
        OrganizationImage(
            repository: "ghcr.io/acme/templates", tag: tag, digest: digest, operatingSystem: .linux,
            size: 2_000_000_000, created: Date(timeIntervalSince1970: 1_794_528_000), publisher: "Platform team",
            signature: signature,
            template: template)
    }

    @Test func anEmptyListSaysWhoSetsIt() {
        #expect(
            TemplateText.lines(ImageRepositoryList(repositories: [], managed: false)) == [
                "No image repository is set. Set yours with `osmates template repositories <repository>`."
            ])
        #expect(
            TemplateText.lines(ImageRepositoryList(repositories: [], managed: true)) == [
                "Your organization names no image repository (managed key ImageRepositories)."
            ])
    }

    @Test func theOrganizationsListSaysWhatItRequires() {
        let list = ImageRepositoryList(
            repositories: ["ghcr.io/acme/templates"], managed: true, otherSourcesAllowed: false,
            signingKeys: [String(repeating: "c", count: 64)])
        #expect(
            TemplateText.lines(list) == [
                "Your organization's image repositories (managed key ImageRepositories):",
                "  ghcr.io/acme/templates",
                "New machines come only from templates pulled from them (managed key AllowOtherMachineSources).",
                "Every pull needs a signature by sha256:cccccccccccc (managed key ImageSigningKeys).",
            ])
    }

    @Test func eachImageIsALineWithItsDigestPublisherAndSignature() {
        let list = ImageRepositoryList(
            repositories: ["ghcr.io/acme/templates", "ghcr.io/acme/other"], managed: false,
            signingKeys: [String(repeating: "d", count: 64)])
        let listing = OrganizationImageListing(
            repositories: list,
            images: [
                Self.image("1.1", signature: .unsigned),
                Self.image(
                    "1.0", signature: ImageSignatureStatus(state: .verified, key: String(repeating: "d", count: 64)),
                    template: "templates-1-0"),
            ],
            problems: [ImageRepositoryProblem(repository: "ghcr.io/acme/other", problem: "ghcr.io refused the login.")])
        let lines = TemplateText.lines(listing)
        #expect(lines.contains("ghcr.io/acme/templates"))
        #expect(
            lines.contains {
                $0.hasPrefix("  1.1  sha256:abababababab  Linux, ") && $0.hasSuffix("not signed, so it can't be pulled")
            })
        #expect(
            lines.contains {
                $0.hasPrefix("  1.0  sha256:abababababab  Linux, ") && $0.contains("published by Platform team")
                    && $0.contains("signed by sha256:dddddddddddd") && $0.hasSuffix("pulled as templates-1-0")
            })
        #expect(lines.contains("ghcr.io/acme/other can't be listed: ghcr.io refused the login."))
        #expect(!lines.contains { $0.hasPrefix("Pull one with") }, "the only pullable one is pulled already")
    }
}
