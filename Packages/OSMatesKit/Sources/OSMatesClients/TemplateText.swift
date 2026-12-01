import Foundation
import OSMatesDomain

// What `template list --remote` and `template repositories` print of the organization's images (ADR-0197).
public enum TemplateText {
    public static func lines(_ list: ImageRepositoryList) -> [String] {
        guard !list.repositories.isEmpty else {
            return list.managed
                ? ["Your organization names no image repository (managed key ImageRepositories)."]
                : ["No image repository is set. Set yours with `osmates template repositories <repository>`."]
        }
        let whose =
            list.managed
            ? "Your organization's image repositories (managed key ImageRepositories):"
            : "Your image repositories:"
        var lines = [whose] + list.repositories.map { "  \($0)" }
        if !list.otherSourcesAllowed {
            lines.append(
                "New machines come only from templates pulled from them (managed key AllowOtherMachineSources).")
        }
        if let keys = list.signingKeys {
            let named =
                keys.isEmpty
                ? "no key that can be read"
                : keys.map { "sha256:\($0.prefix(12))" }.joined(
                    separator: ", ")
            lines.append("Every pull needs a signature by \(named) (managed key ImageSigningKeys).")
        }
        return lines
    }

    public static func lines(_ listing: OrganizationImageListing) -> [String] {
        var lines = lines(listing.repositories)
        guard !listing.repositories.repositories.isEmpty else { return lines }
        if listing.images.isEmpty, listing.problems.isEmpty {
            lines.append("They hold no OSMates machine image.")
        }
        for repository in listing.repositories.repositories {
            let images = listing.images.filter { $0.repository == repository }
            guard !images.isEmpty else { continue }
            lines.append("")
            lines.append(repository)
            lines += images.map(line)
        }
        for problem in listing.problems {
            lines.append("")
            lines.append("\(problem.repository) can't be listed: \(problem.problem)")
        }
        if listing.images.contains(where: { $0.template == nil && $0.isPullable }) {
            lines.append("")
            lines.append("Pull one with `osmates template pull <repository>@<digest> <name>`.")
        }
        return lines
    }

    // "  1.2  sha256:0a1b2c3d4e5f  Linux, 2.1 GB, 2026-11-12, published by Jane, signed by sha256:9f8e7d6c5b4a"
    static func line(_ image: OrganizationImage) -> String {
        var facts = [
            image.operatingSystem.spoken, image.size.formatted(.byteCount(style: .file)),
        ]
        if let created = image.created {
            facts.append(created.formatted(.iso8601.year().month().day()))
        }
        if let publisher = image.publisher {
            facts.append("published by \(publisher)")
        }
        if let signature = image.signature {
            switch signature.state {
            case .verified: facts.append("signed by sha256:\((signature.key ?? "").prefix(12))")
            case .unsigned: facts.append("not signed, so it can't be pulled")
            case .invalid: facts.append("its signature doesn't hold (\(signature.reason ?? "")), so it can't be pulled")
            }
        }
        if let template = image.template {
            facts.append("pulled as \(template)")
        }
        return "  \(image.tag)  sha256:\(image.shortDigest)  " + facts.joined(separator: ", ")
    }
}
