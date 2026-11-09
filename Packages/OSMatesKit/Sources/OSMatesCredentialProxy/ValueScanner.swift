import Foundation
import OSMatesDomain

// Replaces each pattern in a stream as it passes, leftmost first and the longest at a place (ADR-0160 point 9). It holds
// back only a tail that could still begin a match, so a value split across reads, frames or chunks is still found, and
// bytes that can begin none pass at once.
public struct ValueScanner: Sendable {
    public let patterns: [CredentialSubstitution.ResponsePattern]
    private let starts: [Bool]
    private let longest: Int
    private var held: [UInt8] = []
    public private(set) var replacements = 0
    // Which patterns matched at least once, by their index.
    public private(set) var matched: Set<Int> = []

    // Patterns without bytes are left out; among equal matches the first given wins.
    public init(_ patterns: [CredentialSubstitution.ResponsePattern]) {
        let kept = patterns.filter { !$0.match.isEmpty }
        self.patterns = kept
        var starts = [Bool](repeating: false, count: 256)
        for pattern in kept { starts[Int(pattern.match[0])] = true }
        self.starts = starts
        longest = kept.map(\.match.count).max() ?? 0
    }

    public var isEmpty: Bool { patterns.isEmpty }

    // The bytes that can go on now.
    public mutating func feed(_ bytes: some Collection<UInt8>) -> [UInt8] {
        guard !patterns.isEmpty else { return Array(bytes) }
        if held.isEmpty {
            return scan(Array(bytes), final: false)
        }
        held += bytes
        let input = held
        held = []
        return scan(input, final: false)
    }

    // Everything still held, at the stream's end.
    public mutating func finish() -> [UInt8] {
        let input = held
        held = []
        return patterns.isEmpty ? input : scan(input, final: true)
    }

    // A whole value, as a field's.
    public mutating func whole(_ bytes: [UInt8]) -> [UInt8] {
        feed(bytes) + finish()
    }

    private mutating func scan(_ input: [UInt8], final: Bool) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var index = 0
        var copied = 0
        let count = input.count
        while index < count {
            guard starts[Int(input[index])] else {
                index += 1
                continue
            }
            switch match(in: input, at: index, final: final) {
            case .none:
                index += 1
            case .partial:
                output += input[copied..<index]
                held = Array(input[index...])
                return output
            case .found(let pattern):
                output += input[copied..<index]
                output += patterns[pattern].replacement
                replacements += 1
                matched.insert(pattern)
                index += patterns[pattern].match.count
                copied = index
            }
        }
        output += input[copied..<count]
        return output
    }

    private enum Match {
        case none
        // The input ends inside what could still be a pattern.
        case partial
        case found(Int)
    }

    // The longest pattern whole at `index`; a partial one only while it could still be longer than any found.
    private func match(in input: [UInt8], at index: Int, final: Bool) -> Match {
        let available = input.count - index
        var found: Int?
        var foundLength = 0
        var couldGrow = false
        for (number, pattern) in patterns.enumerated() {
            let match = pattern.match
            if match.count <= available {
                if match.count > foundLength, input[index..<(index + match.count)].elementsEqual(match) {
                    found = number
                    foundLength = match.count
                }
            } else if !final, match.count > foundLength,
                input[index..<input.count].elementsEqual(match[0..<available])
            {
                couldGrow = true
            }
        }
        if couldGrow { return .partial }
        return found.map(Match.found) ?? .none
    }
}

// Every placeholder of a machine in a request's body or trailers, which go on as they came and are reported.
public struct PlaceholderFinder: Sendable {
    private var scanner: ValueScanner
    private let credentials: [CredentialID]

    public init(_ entries: [CredentialPlanEntry]) {
        credentials = entries.map(\.credential)
        scanner = ValueScanner(
            entries.map {
                CredentialSubstitution.ResponsePattern(
                    match: Array($0.placeholder.utf8), replacement: Array($0.placeholder.utf8))
            })
    }

    public mutating func feed(_ bytes: some Collection<UInt8>) {
        _ = scanner.feed(bytes)
    }

    public mutating func finish() -> [CredentialID] {
        _ = scanner.finish()
        return scanner.matched.sorted().map { credentials[$0] }
    }
}
