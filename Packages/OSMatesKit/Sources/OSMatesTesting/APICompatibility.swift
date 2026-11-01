import Foundation

// docs/reference against the last release's, as named facts; text is never compared (ADR-0130 point 12).
public enum APICompatibility {
    public enum Class: String, Hashable, Sendable {
        case breaking, addition, other
    }

    public struct Change: Hashable, Sendable, CustomStringConvertible {
        public var kind: Class
        public var fact: String
        public var detail: String

        public var description: String {
            "\(kind.rawValue): \(fact): \(detail)"
        }
    }

    public struct Verdict: Hashable, Sendable {
        public var changes: [Change]
        public var notices: [String]
        public var errors: [String]
    }

    public static let noticesShown = 50

    // Before 1.0.0 everything is a notice.
    public static func verdict(current: APIReference, baseline: APIReference?, tag: String) -> Verdict {
        var errors: [String] = []
        if current.version.major >= 1 {
            errors += current.positionalKeys.map { "\($0) is a positional key, which 1.0.0 cannot ship with." }
        }
        guard let baseline else {
            return Verdict(
                changes: [], notices: ["::notice title=API::no release to compare with"],
                errors: errors.map { "::error title=API::\($0)" })
        }
        let changes = changes(from: baseline, to: current)
        let count = { (kind: Class) in changes.filter { $0.kind == kind }.count }
        var notices = [
            "::notice title=API::\(count(.breaking)) breaking, \(count(.addition)) additions, \(count(.other)) other "
                + "since \(tag)"
        ]
        notices += changes.prefix(noticesShown).map { "::notice title=API::\($0)" }
        if changes.count > noticesShown {
            notices.append("::notice title=API::and \(changes.count - noticesShown) more")
        }
        if baseline.version.major >= 1 {
            let (old, new) = (baseline.version, current.version)
            if new < old {
                errors.append("MARKETING_VERSION \(new) is below \(old), the version of \(tag).")
            }
            if new.major == old.major, count(.breaking) > 0 {
                errors.append(
                    "\(count(.breaking)) breaking changes since \(tag) need the next major, \(old.major + 1).0.0.")
            }
            if new.major == old.major, new.minor == old.minor, new.patch > old.patch, count(.addition) > 0 {
                errors.append("\(count(.addition)) additions since \(tag) need a minor release, not \(new).")
            }
            if new == old, count(.addition) > 0 {
                notices.append("::notice title=API::the release with these additions needs at least a minor version")
            }
        }
        return Verdict(changes: changes, notices: notices, errors: errors.map { "::error title=API::\($0)" })
    }

    public static func changes(from baseline: APIReference, to current: APIReference) -> [Change] {
        let keys = Set(baseline.facts.keys).union(current.facts.keys)
        let removed = Set(keys.filter { current.facts[$0] == nil })
        let added = Set(keys.filter { baseline.facts[$0] == nil })
        var changes: [Change] = []
        for key in keys.sorted() {
            switch (baseline.facts[key], current.facts[key]) {
            case (_?, nil):
                // A removed command or property names its own removal; its contents add nothing.
                guard !hasAncestor(key, in: removed) else { continue }
                changes.append(Change(kind: .breaking, fact: key, detail: "removed"))
            case (nil, let new?):
                guard !hasAncestor(key, in: added) else { continue }
                changes.append(Change(kind: classOfAddition(new), fact: key, detail: "added"))
            case (let old?, let new?):
                changes += compare(old, new).map { Change(kind: $0.kind, fact: key, detail: $0.detail) }
            case (nil, nil):
                break
            }
        }
        return changes
    }

    // Keys nest by " " for commands and by "." "[]" "{}" "<case>" "|branch" for schema paths.
    static func hasAncestor(_ key: String, in keys: Set<String>) -> Bool {
        var parent = key
        while let cut = parent.lastIndex(where: { " .[{<|".contains($0) }) {
            parent = String(parent[..<cut])
            if keys.contains(parent) { return true }
        }
        return false
    }

    // A new required argument or property: a caller that left it out, or an output of the major without it, breaks.
    static func classOfAddition(_ fact: APIReference.Fact) -> Class {
        switch fact {
        case .argument(let argument) where !argument.optional: .breaking
        case .node(let node, _) where node.required && !node.isVariant: .breaking
        default: .addition
        }
    }

    static func compare(_ old: APIReference.Fact, _ new: APIReference.Fact) -> [(kind: Class, detail: String)] {
        switch (old, new) {
        case (.present, .present):
            return []
        case (.value(let a), .value(let b)):
            return a == b ? [] : [(.breaking, "\(a) became \(b)")]
        case (.other(let a), .other(let b)):
            return a == b ? [] : [(.other, "\(a) became \(b)")]
        case (.taskSupport(let a), .taskSupport(let b)):
            guard a != b else { return [] }
            return [(b == "forbidden" ? .breaking : .addition, "task support \(a) became \(b)")]
        case (.argument(let a), .argument(let b)):
            return compare(a, b)
        case (.node(let a, let direction), .node(let b, _)):
            return compare(a, b, direction: direction)
        default:
            return [(.breaking, "\(old) became \(new)")]
        }
    }

    static func compare(_ old: APIReference.Argument, _ new: APIReference.Argument) -> [(kind: Class, detail: String)] {
        var found: [(Class, String)] = []
        if old.kind != new.kind {
            found.append((.breaking, "a \(old.kind) became a \(new.kind)"))
        }
        if old.optional != new.optional {
            found.append(new.optional ? (.addition, "made optional") : (.breaking, "made required"))
        }
        if old.repeating != new.repeating {
            found.append(new.repeating ? (.addition, "takes it more than once") : (.breaking, "takes it once only"))
        }
        found += values(old.values, new.values, removedIs: .breaking)
        if old.defaultValue != new.defaultValue {
            found.append((.other, "default \(old.defaultValue ?? "none") became \(new.defaultValue ?? "none")"))
        }
        return found
    }

    static func compare(_ old: APIReference.Node, _ new: APIReference.Node, direction: APIReference.Direction)
        -> [(kind: Class, detail: String)]
    {
        var found: [(Class, String)] = []
        if old.types != new.types {
            found.append((.breaking, "type \(old.types) became \(new.types)"))
        }
        if old.format != new.format {
            found.append((.breaking, "format \(old.format ?? "none") became \(new.format ?? "none")"))
        }
        if old.required != new.required, !old.isVariant {
            switch direction {
            case .input: found.append(new.required ? (.breaking, "made required") : (.addition, "made optional"))
            case .output: found.append((.breaking, new.required ? "made required" : "made optional"))
            }
        }
        found += values(old.values, new.values, removedIs: .breaking)
        if direction == .input {
            found += bounds(old, new)
        } else if old.bounds != new.bounds {
            found.append((.other, "bounds \(old.bounds) became \(new.bounds)"))
        }
        if old.defaultValue != new.defaultValue {
            found.append((.other, "default \(old.defaultValue ?? "none") became \(new.defaultValue ?? "none")"))
        }
        return found
    }

    static func values(_ old: Set<String>?, _ new: Set<String>?, removedIs: Class) -> [(kind: Class, detail: String)] {
        switch (old, new) {
        case (nil, nil):
            return []
        case (let old?, nil):
            return [(.addition, "takes any value, not only \(old.sorted())")]
        case (nil, let new?):
            return [(.breaking, "takes only \(new.sorted())")]
        case (let old?, let new?):
            var found: [(Class, String)] = []
            let gone = old.subtracting(new).sorted()
            let more = new.subtracting(old).sorted()
            if !gone.isEmpty { found.append((removedIs, "values \(gone) removed")) }
            if !more.isEmpty { found.append((.addition, "values \(more) added")) }
            return found
        }
    }

    // A lower bound that rises, or an upper one that falls or appears, takes values that worked before.
    static func bounds(_ old: APIReference.Node, _ new: APIReference.Node) -> [(kind: Class, detail: String)] {
        var found: [(Class, String)] = []
        for name in Set(old.bounds.keys).union(new.bounds.keys).sorted() {
            let isLower = name.hasPrefix("min") || name == "exclusiveMinimum"
            switch (old.bounds[name], new.bounds[name]) {
            case (let a?, let b?) where a != b:
                let narrowed = isLower ? b > a : b < a
                found.append((narrowed ? .breaking : .addition, "\(name) \(a) became \(b)"))
            case (nil, let b?):
                found.append((.breaking, "\(name) \(b) added"))
            case (let a?, nil):
                found.append((.addition, "\(name) \(a) removed"))
            default:
                break
            }
        }
        return found
    }
}

// MARKETING_VERSION, read as SemVer 2.0.0's major.minor.patch.
public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let major = parts[0], let minor = parts[1], let patch = parts[2],
            major >= 0, minor >= 0, patch >= 0
        else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    // The value of `MARKETING_VERSION = ...` in an xcconfig.
    public init?(xcconfig: String) {
        let line = xcconfig.split(whereSeparator: \.isNewline).first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("MARKETING_VERSION")
        }
        guard let value = line?.split(separator: "=", maxSplits: 1).last else { return nil }
        self.init(value.trimmingCharacters(in: .whitespaces))
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}
