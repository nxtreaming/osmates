import Foundation

// What people call a machine: free text, one visible line, the same after normalization in osmatesd and every client
// (ADR-0235).
public enum MachineName {
    public static let maximumLength = 64

    public enum Problem: String, Error, Codable, Hashable, Sendable, CaseIterable, CustomStringConvertible {
        case empty
        case tooLong
        case hiddenCharacters
        case separator
        case identifier

        public var description: String {
            switch self {
            case .empty: "Enter a name."
            case .tooLong: "A name has at most \(MachineName.maximumLength) characters."
            case .hiddenCharacters: "A name can't have control or invisible characters."
            case .separator: "A name can't have a slash or a colon."
            case .identifier: "A name can't be a machine identifier."
            }
        }
    }

    // NFC, each run of white space one space, none at either end.
    public static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var space = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.isWhitespace {
                space = !scalars.isEmpty
                continue
            }
            if space {
                scalars.append(" ")
                space = false
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    // Of a normalized name: `<machine>:<path>` splits at the first colon, and an identifier never reads as a name.
    public static func problem(of name: String) -> Problem? {
        // Joiners and variation selectors alone show nothing.
        if name.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) { return .empty }
        if name.unicodeScalars.count > maximumLength { return .tooLong }
        if name.unicodeScalars.contains(where: { GuestText.isControl($0) || GuestText.isHidden($0) }) {
            return .hiddenCharacters
        }
        if name.contains("/") || name.contains(":") { return .separator }
        if VirtualMachineID(name) != nil { return .identifier }
        return nil
    }

    public static func validate(_ name: String) throws {
        if let problem = problem(of: name) {
            throw MachineConfigurationError.invalidName(name, problem)
        }
    }

    // What two names compare by: case folded and joiners and variation selectors left out, so two names that look
    // the same are one; accents, widths and scripts kept.
    public static func key(_ name: String) -> String {
        var shown = String.UnicodeScalarView()
        shown.append(contentsOf: normalized(name).unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        return String(shown).folding(options: .caseInsensitive, locale: nil)
    }
}

// A machine's name in ssh, on the network and in a Linux guest: a DNS label (RFC 1123), as a machine's one name was
// before it had two (ADR-0235).
public enum HostName {
    public static let maximumLength = 63

    public static func isValid(_ text: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        return (1...maximumLength).contains(text.count) && text.allSatisfy(allowed.contains) && text.first != "-"
            && text.last != "-"
    }

    public static func validate(_ hostName: String) throws {
        guard isValid(hostName) else { throw MachineConfigurationError.invalidHostName(hostName) }
    }

    // Windows installed from an ISO takes it as its computer name, a NetBIOS name.
    public static func windowsProblem(of hostName: String) -> MachineRequestProblem.Reason? {
        if hostName.count > WindowsInstallation.maximumNameLength {
            return .windowsHostNameTooLong(maximum: WindowsInstallation.maximumNameLength)
        }
        if !hostName.isEmpty, hostName.allSatisfy(\.isNumber) { return .windowsHostNameAllDigits }
        return nil
    }

    public static func fallback(for system: GuestOperatingSystem) -> String {
        switch system {
        case .windows: "windows"
        case .linux: "linux"
        case .macOS: "macos"
        case .freeBSD: "freebsd"
        }
    }

    public static func limit(windowsFromISO: Bool) -> Int {
        windowsFromISO ? WindowsInstallation.maximumNameLength : maximumLength
    }

    // A name that is a host name once lowercased is that; any other is spelled in ASCII letters by ICU, each run of
    // other characters one hyphen. Cut to the limit; nothing left is the system's word, and only digits on Windows take
    // "windows-" before them.
    public static func base(
        from name: String, system: GuestOperatingSystem = .linux, windowsFromISO: Bool = false
    ) -> String {
        let limit = limit(windowsFromISO: windowsFromISO)
        let lowered = name.lowercased()
        var base: String
        if isValid(lowered), lowered.count <= limit {
            base = lowered
        } else {
            let latin =
                name.applyingTransform(StringTransform(rawValue: "Any-Latin; Latin-ASCII"), reverse: false) ?? name
            base = ""
            for character in latin.lowercased() {
                if character.isASCII, character.isLetter || character.isNumber {
                    base.append(character)
                } else if !base.isEmpty, base.last != "-" {
                    base.append("-")
                }
            }
            base = trimmed(String(base.prefix(limit)))
        }
        if base.isEmpty { return fallback(for: system) }
        if system == .windows, base.allSatisfy(\.isNumber) {
            return trimmed(String("windows-\(base)".prefix(limit)))
        }
        return base
    }

    // `base(from:)`, then -2, -3 and on, the base cut to fit, past every one `isTaken` holds. Made once and stored, so
    // a later ICU changes no machine's.
    public static func derived(
        from name: String, system: GuestOperatingSystem = .linux, windowsFromISO: Bool = false,
        isTaken: (String) -> Bool = { _ in false }
    ) -> String {
        numbered(
            base(from: name, system: system, windowsFromISO: windowsFromISO),
            limit: limit(windowsFromISO: windowsFromISO),
            isTaken: isTaken)
    }

    public static func numbered(_ base: String, limit: Int = maximumLength, isTaken: (String) -> Bool) -> String {
        var candidate = base
        var number = 1
        while isTaken(candidate), number < 10_000 {
            number += 1
            let suffix = "-\(number)"
            candidate = trimmed(String(base.prefix(limit - suffix.count))) + suffix
        }
        return candidate
    }

    private static func trimmed(_ text: String) -> String {
        var text = Substring(text)
        while text.last == "-" { text.removeLast() }
        while text.first == "-" { text.removeFirst() }
        return String(text)
    }
}

// A machine's two names (ADR-0235).
public struct MachineNames: Codable, Hashable, Sendable {
    public var name: String
    public var hostName: String

    public init(name: String, hostName: String) {
        self.name = name
        self.hostName = hostName
    }
}

// The library's machines, online and offline, its creations and the names a check or a clone holds: no two share a
// name in either form, compared by `MachineName.key` (ADR-0235 point 4).
public struct MachineNameIndex: Hashable, Sendable {
    public enum Holder: Hashable, Sendable {
        case machine(VirtualMachineID)
        case creation(VirtualMachineID)
        case reserved
    }

    public struct Entry: Hashable, Sendable {
        public var holder: Holder
        public var names: MachineNames

        public init(_ holder: Holder, _ names: MachineNames) {
            self.holder = holder
            self.names = names
        }

        public init(_ holder: Holder, name: String, hostName: String) {
            self.init(holder, MachineNames(name: name, hostName: hostName))
        }

        var id: VirtualMachineID? {
            switch holder {
            case .machine(let id), .creation(let id): id
            case .reserved: nil
            }
        }
    }

    public private(set) var entries: [Entry]

    public init(_ entries: [Entry] = []) {
        self.entries = entries
    }

    public mutating func add(_ entry: Entry) {
        entries.append(entry)
    }

    // The entry other than `id`'s whose name or host name is `text`.
    public func holder(of text: String, besides id: VirtualMachineID? = nil) -> Entry? {
        let key = MachineName.key(text)
        return entries.first { entry in
            (id == nil || entry.id != id)
                && (MachineName.key(entry.names.name) == key || MachineName.key(entry.names.hostName) == key)
        }
    }

    public func isTaken(_ text: String, besides id: VirtualMachineID? = nil) -> Bool {
        holder(of: text, besides: id) != nil
    }

    // The first of a candidate's names another entry holds: its name, then its host name.
    public func conflict(
        with names: MachineNames, checkingHostName: Bool = true, besides id: VirtualMachineID? = nil
    ) -> (field: MachineRequestProblem.Field, entry: Entry)? {
        if let entry = holder(of: names.name, besides: id) { return (.name, entry) }
        if checkingHostName, let entry = holder(of: names.hostName, besides: id) { return (.hostName, entry) }
        return nil
    }

    // The problem a taken name gives, for the field it is in.
    public func problem(
        with names: MachineNames, checkingHostName: Bool = true, besides id: VirtualMachineID? = nil
    ) -> MachineRequestProblem? {
        guard let (field, entry) = conflict(with: names, checkingHostName: checkingHostName, besides: id) else {
            return nil
        }
        let text = field == .name ? names.name : names.hostName
        if case .creation = entry.holder {
            return MachineRequestProblem(field, .nameTakenByCreation(text))
        }
        return MachineRequestProblem(field, .nameTaken(text))
    }

    // The template's family name, numbered past the names in use with its host name: "Ubuntu" and ubuntu, else "Ubuntu
    // 2" and ubuntu-2, the first number at which neither is in use.
    public func suggestion(
        for base: String, system: GuestOperatingSystem, windowsFromISO: Bool = false
    ) -> MachineNames {
        for number in 1...10_000 {
            let name = number == 1 ? base : "\(base) \(number)"
            let hostName = HostName.base(from: name, system: system, windowsFromISO: windowsFromISO)
            if !isTaken(name), !isTaken(hostName) {
                return MachineNames(name: name, hostName: hostName)
            }
        }
        return MachineNames(name: base, hostName: HostName.base(from: base, system: system))
    }

    public func suggestion(for template: MachineTemplate) -> MachineNames {
        suggestion(for: template.machineName, system: template.system, windowsFromISO: template.namesWindowsPC)
    }
}

// What a command's `<machine>`, a tool's `vm` or a request's machine names: an identifier, a host name or a name, in
// that order, then a run from a spec file by its spec's name (ADR-0235 point 7).
public struct MachineReference: Hashable, Sendable, CustomStringConvertible {
    public enum Match: Int, Comparable, Sendable {
        case identifier, hostName, name

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var description: String { text }

    // An identifier names only its machine: a reference that parses as one never falls through to names.
    public var identifier: VirtualMachineID? {
        VirtualMachineID(text)
    }

    // How it names this machine, if it does.
    public func match(id: VirtualMachineID, name: String, hostName: String?) -> Match? {
        if let identifier { return identifier == id ? .identifier : nil }
        if let hostName, hostName.compare(text, options: [.caseInsensitive, .literal]) == .orderedSame {
            return .hostName
        }
        return MachineName.key(name) == MachineName.key(text) ? .name : nil
    }

    public func names(id: VirtualMachineID, name: String, hostName: String?) -> Bool {
        match(id: id, name: name, hostName: hostName) != nil
    }

    public func names(_ machine: some ConfiguredMachine) -> Bool {
        names(id: machine.id, name: machine.name, hostName: machine.hostName)
    }

    public func names(_ status: VirtualMachineStatus) -> Bool {
        names(id: status.id, name: status.name, hostName: status.hostName)
    }

    // The one machine it names best, by step.
    public func resolve<Item>(
        _ items: some Sequence<Item>, id: (Item) -> VirtualMachineID, name: (Item) -> String,
        hostName: (Item) -> String?
    ) -> Item? {
        var best: (item: Item, match: Match)?
        for item in items {
            guard let match = match(id: id(item), name: name(item), hostName: hostName(item)) else { continue }
            if best.map({ match < $0.match }) ?? true {
                best = (item, match)
            }
        }
        return best?.item
    }

    public func resolve<Machine: ConfiguredMachine>(_ machines: some Sequence<Machine>) -> Machine? {
        resolve(machines, id: \.id, name: \.name, hostName: { $0.hostName })
    }

    public func resolve(_ statuses: some Sequence<VirtualMachineStatus>) -> VirtualMachineStatus? {
        resolve(statuses, id: \.id, name: \.name, hostName: \.hostName)
    }
}

// One of the runs a reference names when it names more than one (ADR-0235 point 7).
public struct MachineMatch: Codable, Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    public var fromSpecFile: Bool

    public init(id: VirtualMachineID, name: String, fromSpecFile: Bool) {
        self.id = id
        self.name = name
        self.fromSpecFile = fromSpecFile
    }
}
