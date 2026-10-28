import Foundation

// The Mac's account and names, which hiding personal details takes out.
public struct HostTerms: Hashable, Sendable {
    public var home: String
    public var userName: String
    public var fullName: String
    public var computerName: String?
    public var localHostName: String?

    public init(home: String, userName: String, fullName: String, computerName: String?, localHostName: String?) {
        self.home = home
        self.userName = userName
        self.fullName = fullName
        self.computerName = computerName
        self.localHostName = localHostName
    }
}

// What the archive's text may name: the Mac's, every machine's the library, its creations and the audit trail know, and
// what their configurations hold (ADR-0100 point 11).
public struct RedactionTerms: Hashable, Sendable {
    public struct Machine: Hashable, Sendable {
        // A machine's names, the trail's of a renamed or deleted one among them.
        public var names: [String]
        // What its guest calls itself.
        public var hostNames: [String]

        // The guest is untrusted: what it calls itself counts only when it is a host name.
        public init(names: [String], hostNames: [String] = []) {
            self.names = names
            self.hostNames = hostNames.filter(Self.isHostName)
        }

        // RFC 1123's.
        public static func isHostName(_ text: String) -> Bool {
            guard (1...253).contains(text.utf8.count) else { return false }
            return text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                    && label.unicodeScalars.allSatisfy {
                        $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
                    }
            }
        }

        // Windows' computer name, which a clone keeps from its source: the name in capitals, 15 characters at most.
        public var windowsNames: [String] {
            names.map { String($0.uppercased().prefix(15)) }
        }
    }

    public struct Snapshot: Hashable, Sendable {
        public var name: String
        public var id: String

        public init(name: String, id: String) {
            self.name = name
            self.id = id
        }
    }

    public var host: HostTerms
    // In numbering order: the library's by name, then creations, then names only the trail knows.
    public var machines: [Machine]
    public var guestUsers: [String]
    // The Mac folders of shares and workspaces.
    public var folders: [String]
    public var snapshots: [Snapshot]
    // False without osmatesd: machine and guest names are then not known.
    public var namesKnown: Bool

    public init(
        host: HostTerms, machines: [Machine] = [], guestUsers: [String] = [], folders: [String] = [],
        snapshots: [Snapshot] = [], namesKnown: Bool
    ) {
        self.host = host
        self.machines = machines
        self.guestUsers = guestUsers
        self.folders = folders
        self.snapshots = snapshots
        self.namesKnown = namesKnown
    }
}

public enum RedactionKind: String, Codable, CaseIterable, Hashable, Sendable {
    case secret
    case folder
    case home
    case path
    case snapshot
    case machine
    case guestUser = "guest user"
    case macName = "Mac name"
    case userName = "user name"
    case ipAddress = "IP address"
    case hardwareAddress = "hardware address"
}

// One numbering for a whole archive; secrets go whatever the person chose. Order: secrets, folders, the home folder and
// paths under it, names of every kind longest first, IPv4, IPv6, MAC addresses.
public struct Redaction {
    public private(set) var counts: [RedactionKind: Int] = [:]
    public let namesKnown: Bool
    private let hides: Bool
    private let home: String
    private let folders: [String]
    private let names: TermMatcher
    private let computerNames: Set<String>
    private var folderNumbers: [String: Int] = [:]
    private var pathNumbers: [String: Int] = [:]
    private var ipNumbers: [String: Int] = [:]
    private var macNumbers: [String: Int] = [:]

    public init(terms: RedactionTerms, hidesPersonalDetails: Bool) {
        hides = hidesPersonalDetails
        namesKnown = terms.namesKnown
        home = terms.host.home.hasSuffix("/") ? String(terms.host.home.dropLast()) : terms.host.home
        let home = home
        folders = terms.folders.map { $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0 }
            .flatMap { folder in
                folder.hasPrefix(home + "/") ? [folder, "~" + folder.dropFirst(home.count)] : [folder]
            }
            .sorted { $0.count > $1.count }
        // One matcher, so that a longer name of any kind goes before a shorter one inside it: a machine named after one
        // word of the account's full name leaves no other word of it.
        var names: [TermMatcher.Term] = terms.snapshots.map { .init($0.name, "snapshot \($0.id)", .snapshot) }
        for (index, machine) in terms.machines.enumerated() {
            for name in machine.names + machine.windowsNames + machine.hostNames {
                names.append(.init(name, "machine-\(index + 1)", .machine))
            }
        }
        names += terms.guestUsers.map { .init($0, "<guest-user>", .guestUser) }
        let macs = [terms.host.computerName, terms.host.localHostName].compactMap(\.self)
        names += macs.map { .init($0, "<mac>", .macName) }
        names += [terms.host.userName, terms.host.fullName].map { .init($0, "<user>", .userName) }
        self.names = TermMatcher(names)
        computerNames = Set(
            (terms.machines.flatMap { $0.names + $0.windowsNames + $0.hostNames } + macs).map(TermMatcher.fold))
    }

    public mutating func apply(_ text: String) -> String {
        var result = scrubSecrets(text)
        guard hides, !result.isEmpty else { return result }
        result = result.precomposedStringWithCanonicalMapping
        result = replaceFolders(result)
        result = replaceHomeAndPaths(result)
        result = names.apply(result, counts: &counts, computerNames: computerNames)
        result = replaceIPv4(result)
        result = replaceIPv6(result)
        return replaceHardwareAddresses(result)
    }

    // MARK: - Secrets

    private static let secrets: [(NSRegularExpression, String)] = [
        (
            #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#,
            "[private key left out]"
        ),
        (#"(?i)\b((?:proxy-)?authorization)(\s*[:=]\s*)[^\n]+"#, "$1$2<secret>"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <secret>"),
        (#"(?i)\b(password|passwd|secret|token|api_key|apikey)(\s*[=:]\s*)\S+"#, "$1$2<secret>"),
        (#"\b([A-Za-z][A-Za-z0-9+.-]*://)[^/\s@]+@"#, "$1<secret>@"),
        (
            #"\b(?:gh[posur]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|xox[abp]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16})"#,
            "<secret>"
        ),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    private mutating func scrubSecrets(_ text: String) -> String {
        var result = text
        for (expression, template) in Self.secrets {
            let range = NSRange(result.startIndex..., in: result)
            let found = expression.numberOfMatches(in: result, range: range)
            guard found > 0 else { continue }
            counts[.secret, default: 0] += found
            result = expression.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }

    // MARK: - Folders, home and paths

    private static let pathEnd = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "\"'`,;:)]}>|<\\"))

    private mutating func replaceFolders(_ text: String) -> String {
        var result = text
        for folder in folders where !folder.isEmpty && result.contains(folder) {
            result = replacing(folder, in: result, kind: .folder) { this in
                let number = this.folderNumbers[folder] ?? this.folderNumbers.count + 1
                this.folderNumbers[folder] = number
                return "<folder-\(number)>"
            }
        }
        return result
    }

    // Whole occurrences: the next character ends a path or starts its next component.
    private mutating func replacing(
        _ needle: String, in text: String, kind: RedactionKind, with replacement: (inout Redaction) -> String
    ) -> String {
        var result = ""
        var rest = text[...]
        while let range = rest.range(of: needle) {
            let next = rest[range.upperBound...].unicodeScalars.first
            let ends = next.map { $0 == "/" || Self.pathEnd.contains($0) } ?? true
            result += rest[..<range.lowerBound]
            if ends {
                result += replacement(&self)
                counts[kind, default: 0] += 1
            } else {
                result += rest[range]
            }
            rest = rest[range.upperBound...]
        }
        return result + rest
    }

    static let homeFolders: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications",
    ]
    static let libraryFolders = [
        "Application Support", "Group Containers", "Saved Application State", "Mobile Documents", "Caches",
        "Containers", "Logs", "Preferences", "LaunchAgents", "HTTPStorages", "WebKit", "Developer",
    ]

    static func isOwnFolder(_ name: String) -> Bool {
        name == "OSMates" || name == "DiagnosticReports" || name.lowercased().hasPrefix("com.osmates.")
            || name == "org.sparkle-project.Sparkle"
    }

    static func isIdentifier(_ name: String) -> Bool {
        let stem = name.split(separator: ".").first.map(String.init) ?? name
        return UUID(uuidString: stem) != nil
    }

    // The home folder wherever it is, after `file://` or a firmlink's `/System/Volumes/Data` too, and a `~/` that starts
    // a path become `~`, and the components under it are numbered.
    private mutating func replaceHomeAndPaths(_ text: String) -> String {
        let findsHome = home.count > 1 && text.contains(home)
        guard findsHome || text.contains("~/") else { return text }
        var result = ""
        var rest = text[...]
        while let found = nextHome(in: text, from: rest, findsHome: findsHome) {
            let before = text[..<found.range.lowerBound].unicodeScalars.last
            result += rest[..<found.range.lowerBound] + "~"
            if found.isHome {
                counts[.home, default: 0] += 1
            }
            rest = rest[found.range.upperBound...]
            guard rest.first == "/" else { continue }
            result += "/"
            rest = rest.dropFirst()
            result += components(&rest, quote: before == "\"" || before == "'" ? before : nil)
        }
        return result + rest
    }

    // The earlier of a whole home folder and a `~` before `/` that no letter, digit or `/` precedes.
    private func nextHome(in text: String, from rest: Substring, findsHome: Bool)
        -> (range: Range<String.Index>, isHome: Bool)?
    {
        var homeRange: Range<String.Index>?
        var search = rest
        while findsHome, let found = search.range(of: home) {
            let next = text[found.upperBound...].unicodeScalars.first
            if next.map({ $0 == "/" || Self.pathEnd.contains($0) }) ?? true {
                homeRange = found
                break
            }
            search = text[found.upperBound...]
        }
        search = rest[..<(homeRange?.lowerBound ?? rest.endIndex)]
        while let found = search.range(of: "~/") {
            let before = text[..<found.lowerBound].unicodeScalars.last
            if before.map({ !CharacterSet.alphanumerics.contains($0) && $0 != "/" }) ?? true {
                return (found.lowerBound..<text.index(after: found.lowerBound), isHome: false)
            }
            search = text[found.upperBound..<search.endIndex]
        }
        return homeRange.map { ($0, isHome: true) }
    }

    // ~/Documents/clientX/repo becomes ~/Documents/<path-1>/<path-2>; the standard folders, Library's, OSMates' own,
    // what ~/Applications holds and identifiers stay. `rest` starts after `~/`; a path in quotes ends at the quote.
    private mutating func components(_ rest: inout Substring, quote: Unicode.Scalar?) -> String {
        var result = ""
        var depth = 0
        var underLibrary = false
        var own = false
        while !rest.isEmpty {
            let component: Substring
            if depth == 1, underLibrary, let known = Self.libraryFolders.first(where: { rest.hasPrefix($0) }) {
                component = rest.prefix(known.count)
            } else {
                component = rest[..<Self.componentEnd(in: rest, quote: quote)]
            }
            let name = String(component)
            if !own, !name.isEmpty, name != ".", name != "..", !Self.isIdentifier(name) {
                let keeps =
                    switch depth {
                    case 0: Self.homeFolders.contains(name)
                    case 1 where underLibrary: Self.libraryFolders.contains(name)
                    case 2 where underLibrary: Self.isOwnFolder(name)
                    default: false
                    }
                if depth == 0 { underLibrary = name == "Library" }
                // Apps' names and what OSMates keeps in its own folders say nothing of the person.
                own = (depth == 0 && name == "Applications") || (depth == 2 && underLibrary && keeps)
                if keeps {
                    result += name
                } else {
                    let number = pathNumbers[name] ?? pathNumbers.count + 1
                    pathNumbers[name] = number
                    counts[.path, default: 0] += 1
                    result += "<path-\(number)>"
                }
            } else {
                result += name
            }
            rest = rest[component.endIndex...]
            guard rest.first == "/" else { break }
            result += "/"
            rest = rest.dropFirst()
            depth += 1
        }
        return result
    }

    // At `/` or what ends a path; a space goes on to the next `/` when only spaces and a name's characters come before
    // it, and no space just before it: `Acme Corp Merger/plan.iso` is one component, `x.iso to /tmp` is not.
    static func componentEnd(in rest: Substring, quote: Unicode.Scalar?) -> Substring.Index {
        if let quote {
            return rest.unicodeScalars.firstIndex { $0 == "/" || $0 == quote || $0 == "\n" || $0 == "\r" }
                ?? rest.endIndex
        }
        var end = rest.unicodeScalars.firstIndex { $0 == "/" || pathEnd.contains($0) } ?? rest.endIndex
        while end < rest.endIndex, rest.unicodeScalars[end] == " " {
            let after = rest.unicodeScalars[end...]
            guard let next = after.firstIndex(where: { $0 == "/" || ($0 != " " && pathEnd.contains($0)) }),
                after[next] == "/", rest.unicodeScalars[rest.unicodeScalars.index(before: next)] != " "
            else { break }
            end = next
        }
        return end
    }

    // MARK: - Addresses

    private static let ipv4 = try? NSRegularExpression(pattern: #"(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?!\d|\.\d)"#)
    private static let ipv6 = try? NSRegularExpression(
        pattern: #"(?<![0-9A-Za-z:])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,8}(?![0-9A-Za-z:])"#)
    private static let hardware = try? NSRegularExpression(
        pattern: #"(?<![0-9A-Fa-f:-])[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\1[0-9A-Fa-f]{2}){4}(?![0-9A-Fa-f:-])"#)

    // Private, shared, loopback, link-local and multicast addresses stay, and the two that name no host.
    static func isPublic(_ address: IPv4Address) -> Bool {
        let value = address.value
        let kept: [(UInt32, Int)] = [
            (0x0A00_0000, 8), (0xAC10_0000, 12), (0xC0A8_0000, 16), (0x6440_0000, 10), (0x7F00_0000, 8),
            (0xA9FE_0000, 16), (0xE000_0000, 4),
        ]
        guard value != 0, value != 0xFFFF_FFFF else { return false }
        return !kept.contains { base, length in value & IPv4Address.mask(prefixLength: length).value == base }
    }

    static func isPublic(_ address: IPv6Address) -> Bool {
        !(address.isLoopback || address.isUnspecified || address.isLinkLocal || address.isMulticast
            || address.bytes[0] & 0xFE == 0xFC)
    }

    private mutating func replaceIPv4(_ text: String) -> String {
        replaceMatches(of: Self.ipv4, in: text) { this, found in
            guard let address = IPv4Address(found), Self.isPublic(address) else { return nil }
            return this.number(found, in: \.ipNumbers, kind: .ipAddress, as: "ip")
        }
    }

    private mutating func replaceIPv6(_ text: String) -> String {
        guard text.contains(":") else { return text }
        return replaceMatches(of: Self.ipv6, in: text) { this, found in
            // `2a01:4f8::1: no route` matches with its colon, as an empty last group.
            var address = found
            var colon = ""
            if IPv6Address(address) == nil, address.hasSuffix(":"), !address.hasSuffix("::") {
                address.removeLast()
                colon = ":"
            }
            guard let parsed = IPv6Address(address), Self.isPublic(parsed) else { return nil }
            return this.number(address.lowercased(), in: \.ipNumbers, kind: .ipAddress, as: "ip") + colon
        }
    }

    // A machine's address is random and locally administered; only universal unicast ones name hardware.
    private mutating func replaceHardwareAddresses(_ text: String) -> String {
        replaceMatches(of: Self.hardware, in: text) { this, found in
            let bytes = found.split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6, bytes[0] & 0x03 == 0, bytes.contains(where: { $0 != 0 }) else { return nil }
            let key = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
            return this.number(key, in: \.macNumbers, kind: .hardwareAddress, as: "hardware-address")
        }
    }

    private mutating func number(
        _ key: String, in table: WritableKeyPath<Redaction, [String: Int]>, kind: RedactionKind, as label: String
    ) -> String {
        let number = self[keyPath: table][key] ?? self[keyPath: table].count + 1
        self[keyPath: table][key] = number
        counts[kind, default: 0] += 1
        return "<\(label)-\(number)>"
    }

    private mutating func replaceMatches(
        of expression: NSRegularExpression?, in text: String,
        _ replacement: (inout Redaction, String) -> String?
    ) -> String {
        guard let expression else { return text }
        var result = ""
        var last = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let replaced = replacement(&self, String(text[range]))
            else { continue }
            result += text[last..<range.lowerBound] + replaced
            last = range.upperBound
        }
        return result + text[last...]
    }
}

// Names as whole words: a letter, a digit, `_` or `-` next to a match makes it none, and `.` ends a word. A name of
// fewer than 3 characters counts only in a path or after a computer's name and a backslash.
struct TermMatcher {
    struct Term {
        var text: String
        var replacement: String
        var kind: RedactionKind

        init(_ text: String, _ replacement: String, _ kind: RedactionKind) {
            self.text = text
            self.replacement = replacement
            self.kind = kind
        }
    }

    // OSMates' own names, which a guest account or a machine may share, name no person.
    static let ownWords: Set<String> = ["osmates", "osmatesd", "osmatesworker", "osmates-agent"]

    private let expression: NSRegularExpression?
    // By folded text; the first term of a text wins.
    private let replacements: [String: Term]

    init(_ terms: [Term]) {
        var replacements: [String: Term] = [:]
        var variants: [String] = []
        for term in terms {
            let trimmed = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping
            guard !trimmed.isEmpty, !Self.ownWords.contains(Self.fold(trimmed)) else { continue }
            for variant in Set([trimmed, Self.unaccented(trimmed)]) where replacements[Self.fold(variant)] == nil {
                replacements[Self.fold(variant)] = term
                variants.append(variant)
            }
        }
        self.replacements = replacements
        let alternatives = variants.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }.map { variant in
            variant.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
        }
        expression =
            alternatives.isEmpty
            ? nil
            : try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_-])(?:"# + alternatives.joined(separator: "|") + #")(?![\p{L}\p{N}_-])"#,
                options: [.caseInsensitive])
    }

    static func unaccented(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "Đ", with: "D").replacingOccurrences(of: "đ", with: "d")
    }

    static func fold(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static let shortPrefixes = ["/users/", "/home/", "\\users\\"]

    func apply(_ text: String, counts: inout [RedactionKind: Int], computerNames: Set<String>) -> String {
        guard let expression else { return text }
        var result = ""
        var last = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), let term = replacements[Self.fold(String(text[range]))]
            else { continue }
            if text[range].count < 3, !Self.allowsShort(before: text[..<range.lowerBound], computerNames) {
                continue
            }
            result += text[last..<range.lowerBound] + term.replacement
            last = range.upperBound
            counts[term.kind, default: 0] += 1
        }
        return result + text[last...]
    }

    private static func allowsShort(before: Substring, _ computerNames: Set<String>) -> Bool {
        let lowered = before.suffix(8).lowercased()
        if shortPrefixes.contains(where: lowered.hasSuffix) { return true }
        guard before.last == "\\" else { return false }
        let word = before.dropLast().reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let name = fold(String(word.reversed()))
        return computerNames.contains(name) || name.wholeMatch(of: /machine-\d+/) != nil
    }
}
