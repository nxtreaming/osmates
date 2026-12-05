import Foundation

// A name in a registry as the distribution project's reference grammar writes it: `[registry/]repository[:tag]
// [@digest]`. A name without a registry is Docker Hub's, and one there without a namespace is in `library/`, as
// Docker reads it (ADR-0186).
public struct RegistryReference: Codable, Hashable, Sendable, CustomStringConvertible {
    public static let dockerHub = "docker.io"
    public static let defaultTag = "latest"
    // The grammar's NameTotalLengthMax.
    public static let longestName = 255

    // `host[:port]`, the host in lower case.
    public var registry: String
    public var repository: String
    public var tag: String?
    public var digest: OCIDigest?

    public init(registry: String, repository: String, tag: String? = nil, digest: OCIDigest? = nil) {
        self.registry = registry
        self.repository = repository
        self.tag = tag
        self.digest = digest
    }

    public init(parsing text: String) throws(RegistryReferenceError) {
        var rest = Substring(text)
        var digest: OCIDigest?
        if let at = rest.lastIndex(of: "@") {
            guard let parsed = OCIDigest(rest[rest.index(after: at)...]) else { throw .digest(text) }
            digest = parsed
            rest = rest[..<at]
        }
        var tag: String?
        if let colon = rest.lastIndex(of: ":"), !rest[colon...].contains("/") {
            let candidate = String(rest[rest.index(after: colon)...])
            guard Self.isTag(candidate) else { throw .tag(candidate) }
            tag = candidate
            rest = rest[..<colon]
        }
        guard !rest.isEmpty, rest.count <= Self.longestName else { throw .name(text) }
        var registry = Self.dockerHub
        var path = rest
        if let slash = rest.firstIndex(of: "/") {
            let first = rest[..<slash]
            if first.contains(".") || first.contains(":") || first == "localhost" || first.lowercased() != first {
                guard Self.isRegistry(first) else { throw .registry(String(first)) }
                registry = Self.normalized(first)
                path = rest[rest.index(after: slash)...]
            }
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy(Self.isPathComponent) else { throw .name(text) }
        var repository = String(path)
        if registry == Self.dockerHub, components.count == 1 {
            repository = "library/" + repository
        }
        self.init(registry: registry, repository: repository, tag: tag, digest: digest)
    }

    // Canonical: the registry always, and the tag only when one was given.
    public var description: String {
        var text = "\(registry)/\(repository)"
        if let tag {
            text += ":\(tag)"
        }
        if let digest {
            text += "@\(digest)"
        }
        return text
    }

    // What the manifest is asked for by: the digest when there is one, else the tag, else latest.
    public var manifestReference: String {
        digest?.description ?? tag ?? Self.defaultTag
    }

    // The same name with the tag a push gives, or latest.
    public var tagged: RegistryReference {
        var tagged = self
        tagged.digest = nil
        tagged.tag = tag ?? Self.defaultTag
        return tagged
    }

    public func pinned(to digest: OCIDigest) -> RegistryReference {
        var pinned = self
        pinned.digest = digest
        return pinned
    }

    // Docker Hub's API answers on its own host.
    public var apiHost: String {
        registry == Self.dockerHub ? "registry-1.docker.io" : registry
    }

    public var host: String {
        if registry.hasPrefix("["), let end = registry.firstIndex(of: "]") {
            return String(registry[...end])
        }
        return registry.split(separator: ":", maxSplits: 1).first.map(String.init) ?? registry
    }

    // Plain HTTP only to this Mac, as Docker allows for a registry on localhost.
    public var isLoopback: Bool {
        let host = host.lowercased()
        if host == "localhost" || host == "[::1]" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127"
            && parts.allSatisfy { $0.isASCIIDigits() && UInt8($0) != nil }
    }

    // The key Docker's config.json and its credential helpers file the registry's login under.
    public var credentialKey: String {
        registry == Self.dockerHub ? "https://index.docker.io/v1/" : registry
    }

    // The last part of the repository, as a machine's name and host name, when it is a host name (ADR-0235).
    public var suggestedName: String? {
        guard let last = repository.split(separator: "/").last else { return nil }
        let name = last.lowercased().map { $0 == "_" || $0 == "." ? "-" : $0 }
        let text = String(name).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return HostName.isValid(text) ? text : nil
    }

    private static func normalized(_ registry: Substring) -> String {
        let lowered = registry.lowercased()
        return lowered == "index.docker.io" || lowered == "registry-1.docker.io" ? dockerHub : lowered
    }

    // `[\w][\w.-]{0,127}`.
    public static func isTag(_ tag: String) -> Bool {
        guard let first = tag.utf8.first, isWord(first), tag.utf8.count <= 128 else { return false }
        return tag.utf8.allSatisfy { isWord($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") }
    }

    // `[a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*`.
    static func isPathComponent(_ component: Substring) -> Bool {
        let bytes = Array(component.utf8)
        guard let first = bytes.first, let last = bytes.last, isLowerAlphanumeric(first), isLowerAlphanumeric(last)
        else { return false }
        var index = 0
        while index < bytes.count {
            if isLowerAlphanumeric(bytes[index]) {
                index += 1
                continue
            }
            var end = index
            while end < bytes.count, !isLowerAlphanumeric(bytes[end]) {
                end += 1
            }
            let separator = bytes[index..<end]
            let dashes = separator.allSatisfy { $0 == UInt8(ascii: "-") }
            guard
                dashes
                    || [[UInt8(ascii: ".")], [UInt8(ascii: "_")], [UInt8(ascii: "_"), UInt8(ascii: "_")]]
                        .contains(Array(separator))
            else { return false }
            index = end
        }
        return true
    }

    // `host[:port]`: DNS labels of letters, digits and hyphens, or an IPv6 address in brackets.
    static func isRegistry(_ registry: Substring) -> Bool {
        var host = registry
        if registry.hasPrefix("[") {
            guard let end = registry.firstIndex(of: "]") else { return false }
            let address = registry[registry.index(after: registry.startIndex)..<end]
            guard !address.isEmpty, address.allSatisfy({ $0.isHexDigit || $0 == ":" }) else { return false }
            let after = registry[registry.index(after: end)...]
            return after.isEmpty || (after.hasPrefix(":") && isPort(after.dropFirst()))
        }
        if let colon = registry.lastIndex(of: ":") {
            guard isPort(registry[registry.index(after: colon)...]) else { return false }
            host = registry[..<colon]
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return !labels.isEmpty
            && labels.allSatisfy { label in
                let bytes = Array(label.utf8)
                guard let first = bytes.first, let last = bytes.last, bytes.count <= 63 else { return false }
                return isAlphanumeric(first) && isAlphanumeric(last)
                    && bytes.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "-") }
            }
    }

    private static func isPort(_ text: Substring) -> Bool {
        text.isASCIIDigits() && text.count <= 5 && (UInt16(text) ?? 0) > 0
    }

    private static func isLowerAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isLowerAlphanumeric(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    private static func isWord(_ byte: UInt8) -> Bool {
        isAlphanumeric(byte) || byte == UInt8(ascii: "_")
    }
}

public enum RegistryReferenceError: Error, Hashable, Sendable, CustomStringConvertible {
    case name(String)
    case registry(String)
    case tag(String)
    case digest(String)

    public var description: String {
        switch self {
        case .name(let text):
            "\(text) is not an image name: write it as registry/repository:tag, in lower-case letters, digits and "
                + "separators, at most \(RegistryReference.longestName) characters."
        case .registry(let text): "\(text) is not a registry: write it as a host name and an optional port."
        case .tag(let text): "\(text) is not a tag: it has letters, digits, _, . and -, at most 128."
        case .digest(let text): "\(text) has a digest OSMates doesn't read: it takes sha256 and 64 hex digits."
        }
    }
}
