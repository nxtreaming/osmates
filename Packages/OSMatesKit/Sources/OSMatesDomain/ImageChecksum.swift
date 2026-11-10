import Foundation

// How a downloaded disk image is checked: a digest the person gives, or the https URL of the vendor's checksum file
// that lists it (ADR-0090).
public enum ImageChecksum: Codable, Hashable, Sendable {
    case digest(FileDigest)
    case list(URL)

    enum DigestCodingKeys: String, CodingKey { case _0 = "digest" }
    enum ListCodingKeys: String, CodingKey { case _0 = "url" }

    // `sha256:<hex>`, `sha512:<hex>`, a bare 64- or 128-digit hex digest, or an https URL. MD5 and SHA-1 are refused.
    public init(parsing text: String) throws(MachineRequestProblem.Reason) {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("https://") || text.contains("://") {
            guard let url = URL(string: text) else { throw .checksumInvalid }
            try ImageURL.check(url, invalid: .checksumInvalid)
            self = .list(url)
            return
        }
        let (algorithm, hex): (DigestAlgorithm?, Substring) =
            if text.lowercased().hasPrefix("sha256:") {
                (.sha256, text.dropFirst(7))
            } else if text.lowercased().hasPrefix("sha512:") {
                (.sha512, text.dropFirst(7))
            } else {
                (nil, Substring(text))
            }
        let digest = FileDigest(algorithm: algorithm ?? (hex.count == 128 ? .sha512 : .sha256), hex: String(hex))
        guard digest.isWellFormed else { throw .checksumInvalid }
        self = .digest(digest)
    }

    public var isWellFormed: Bool {
        switch self {
        case .digest(let digest): digest.isWellFormed
        case .list(let url): (try? ImageURL.check(url, invalid: .checksumInvalid)) != nil
        }
    }

    // The files OSMates offers, in this order, beside the image, without the image's query.
    public static func candidates(beside image: URL) -> [URL] {
        let bare = ImageURL.withoutQuery(image)
        let name = bare.lastPathComponent
        let folder = bare.deletingLastPathComponent()
        return ["\(name).sha256", "\(name).sha512", "\(name).SHA256SUM", "SHA256SUMS", "SHA512SUMS", "CHECKSUM"]
            .map { folder.appending(path: $0) }
    }

    // A checksum file named after the image may hold the digest alone, as Alpine's do.
    public static func isNamedAfter(_ list: URL, image: URL) -> Bool {
        let name = ImageURL.withoutQuery(image).lastPathComponent
        return ImageURL.withoutQuery(list).lastPathComponent.hasPrefix(name + ".")
    }

    // The digest of `image`'s file in a checksum file, of either algorithm.
    public static func digest(of image: URL, in text: String, list: URL) -> FileDigest? {
        let name = ImageURL.withoutQuery(image).lastPathComponent
        let alone = isNamedAfter(list, image: image)
        return FileDigest.find(name, in: text, algorithm: .sha256, acceptingDigestAlone: alone)
            ?? FileDigest.find(name, in: text, algorithm: .sha512, acceptingDigestAlone: alone)
    }
}

// The rules for a disk image's and a checksum file's URL, and the form of one OSMates keeps and shows: a presigned
// URL carries its credentials in the query (ADR-0090).
public enum ImageURL {
    public static func check(_ url: URL, invalid: MachineRequestProblem.Reason = .imageNotHTTPS)
        throws(MachineRequestProblem.Reason)
    {
        guard url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty else { throw invalid }
        guard url.user() == nil, url.password() == nil else {
            throw invalid == .imageNotHTTPS ? .imageURLHasCredentials : invalid
        }
    }

    public static func withoutQuery(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    public static func shown(_ url: URL) -> String {
        withoutQuery(url).absoluteString
    }
}

extension FileDigest {
    // Lowercase ASCII hex of its algorithm's length.
    public var isWellFormed: Bool {
        FileDigest.isHex(hex, of: algorithm, allowingUppercase: false)
    }
}

// What `--image` and vm_create's `image` name: a catalog image, a path (it has a slash or starts with ~, so a catalog
// name wins over a file of that name in the folder), or a URL (ADR-0090).
public enum ImageReference: Hashable, Sendable {
    case catalog(String)
    case path(String)
    case url(URL)

    public init(_ text: String) throws(MachineRequestProblem.Reason) {
        if text.contains("://") {
            guard let url = URL(string: text) else { throw .imageNotHTTPS }
            self = .url(url)
        } else if text.contains("/") || text.hasPrefix("~") {
            self = .path(text)
        } else {
            self = .catalog(text)
        }
    }
}

extension ImageChecksum: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case digest, list
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .digest: .digest
        case .list: .list
        }
    }
}
