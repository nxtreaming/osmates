import Foundation

// A newer release osmatesd found in the appcast, as its item names it (ADR-0240).
public struct ReleaseOffer: Codable, Hashable, Sendable {
    // `sparkle:shortVersionString`, which About shows.
    public var version: String
    // `sparkle:version`, the CFBundleVersion Sparkle compares.
    public var build: String
    // nil for the default channel.
    public var channel: String?
    public var released: Date?

    public init(version: String, build: String, channel: String? = nil, released: Date? = nil) {
        self.version = version
        self.build = build
        self.channel = channel
        self.released = released
    }

    // As About writes a version (ADR-0092).
    public var shown: String {
        ReleaseStage(version: version, channel: channel) == .beta ? "\(version) beta" : version
    }

    // No signature check: Sparkle checks the feed's and each archive's before it installs.
    public static func appcast(_ data: Data, channels: Set<String>, macOS: MacOSVersion) -> [ReleaseOffer]? {
        let reader = AppcastReader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse() else { return nil }
        // RFC 822, as generate_appcast writes it.
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return reader.items.compactMap { fields in
            guard let build = fields["sparkle:version"], fields["sparkle:channel"].map(channels.contains) ?? true,
                fields["sparkle:minimumSystemVersion"].flatMap({ MacOSVersion($0) }).map({ $0 <= macOS }) ?? true
            else { return nil }
            return ReleaseOffer(
                version: fields["sparkle:shortVersionString"] ?? build, build: build,
                channel: fields["sparkle:channel"],
                released: fields["pubDate"].flatMap(dates.date(from:)))
        }
    }

    // The text of each item's own elements, by their qualified names.
    private final class AppcastReader: NSObject, XMLParserDelegate {
        var items: [[String: String]] = []
        private var depth = 0
        private var itemDepth: Int?
        private var text = ""

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            depth += 1
            text = ""
            if elementName == "item", itemDepth == nil {
                itemDepth = depth
                items.append([:])
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            if let itemDepth, depth == itemDepth + 1 {
                items[items.count - 1][elementName] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if depth == itemDepth {
                itemDepth = nil
            }
            depth -= 1
        }
    }
}

// What osmatesd knows of newer releases, which `osmates status` and the MCP instructions say (ADR-0240).
public struct UpdateStatus: Codable, Hashable, Sendable {
    // Sparkle's automatic checks: off by the person's choice, or by the organization's profile.
    public enum Checks: String, Codable, Hashable, Sendable, CaseIterable {
        case on, off, managedOff
    }

    public var available: ReleaseOffer?
    // The last check that read the appcast.
    public var checked: Date?
    public var checks: Checks

    public init(available: ReleaseOffer?, checked: Date?, checks: Checks) {
        self.available = available
        self.checked = checked
        self.checks = checks
    }
}

// The default channel always, and beta while Include beta versions is on (ADR-0083 point 5, ADR-0216).
public enum UpdateChannels {
    public static let beta = "beta"
    // The app's default; a beta build allows beta until the person turns it off.
    public static let includesBetaVersionsKey = "includesBetaVersions"

    public static func allowed(includesBetaVersions: Bool) -> Set<String> {
        includesBetaVersions ? [beta] : []
    }
}
