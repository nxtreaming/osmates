// Mutations a seed fixes: bit flips, boundary values in bytes and words, the target's words and tokens, inserts, erases,
// copies within the input and splices with another (ADR-0103).
public struct FuzzMutator {
    private var generator: SplitMix64
    private let maximumSize: Int
    private let words: [UInt64]
    private let tokens: [[UInt8]]

    public enum Operator: CaseIterable, Sendable {
        case flipBit, setByte, setWord, putTargetWord, insertToken, insertBytes, erase, copy, splice
    }

    // Boundary values: zero, one, all ones, the signed limits, a ring's and a page's size, and a page's end.
    private static let boundaries: [UInt64] = [
        0, 1, .max, 0x7F, 0x80, 0xFF, 0x7FFF, 0x8000, 0xFFFF, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 16, 4096, 0xFFF0,
    ]

    public init(seed: UInt64, maximumSize: Int, words: [UInt64] = [], tokens: [[UInt8]] = []) {
        generator = SplitMix64(state: seed)
        self.maximumSize = maximumSize
        self.words = words
        self.tokens = tokens.filter { !$0.isEmpty }
    }

    // In 0..<count.
    public mutating func pick(_ count: Int) -> Int {
        precondition(count > 0)
        return Int(generator.next() % UInt64(count))
    }

    public mutating func draw() -> Operator {
        Operator.allCases[pick(Operator.allCases.count)]
    }

    // One to eight operators on `input`; `other` is what a splice takes from.
    public mutating func mutate(_ input: [UInt8], splicing other: [UInt8] = []) -> [UInt8] {
        var output = input
        for _ in 0..<1 + pick(8) {
            apply(draw(), to: &output, other: other)
        }
        if output.isEmpty { output = [UInt8(truncatingIfNeeded: generator.next())] }
        return Array(output.prefix(maximumSize))
    }

    public mutating func apply(_ mutation: Operator, to bytes: inout [UInt8], other: [UInt8] = []) {
        switch mutation {
        case .flipBit:
            guard !bytes.isEmpty else { return insertRandom(into: &bytes) }
            bytes[pick(bytes.count)] ^= 1 << pick(8)
        case .setByte:
            guard !bytes.isEmpty else { return insertRandom(into: &bytes) }
            let value =
                pick(2) == 0 ? UInt8(truncatingIfNeeded: Self.boundaries[pick(Self.boundaries.count)]) : random()
            bytes[pick(bytes.count)] = value
        case .setWord:
            let value = Self.boundaries[pick(Self.boundaries.count)]
            put(pick(2) == 0 ? value : value &+ UInt64(bitPattern: Int64(pick(3) - 1)), into: &bytes)
        case .putTargetWord:
            guard !words.isEmpty else { return apply(.setWord, to: &bytes) }
            // The word, or one of its neighbours a step or a ring entry away.
            let step = [0, 1, -1, 16, -16, 8, -8][pick(7)]
            put(words[pick(words.count)] &+ UInt64(bitPattern: Int64(step)), into: &bytes)
        case .insertToken:
            guard !tokens.isEmpty else { return insertRandom(into: &bytes) }
            bytes.insert(contentsOf: tokens[pick(tokens.count)], at: pick(bytes.count + 1))
        case .insertBytes:
            insertRandom(into: &bytes)
        case .erase:
            guard !bytes.isEmpty else { return }
            let start = pick(bytes.count)
            bytes.removeSubrange(start..<start + 1 + pick(min(16, bytes.count - start)))
        case .copy:
            guard bytes.count > 1 else { return }
            let start = pick(bytes.count)
            let part = Array(bytes[start..<start + 1 + pick(min(32, bytes.count - start))])
            bytes.insert(contentsOf: part, at: pick(bytes.count + 1))
        case .splice:
            guard !other.isEmpty else { return apply(.copy, to: &bytes) }
            let start = pick(other.count)
            let part = other[start..<start + 1 + pick(min(64, other.count - start))]
            let at = pick(bytes.count + 1)
            bytes.replaceSubrange(at..<min(bytes.count, at + part.count), with: part)
        }
    }

    private mutating func random() -> UInt8 {
        UInt8(truncatingIfNeeded: generator.next())
    }

    private mutating func insertRandom(into bytes: inout [UInt8]) {
        let count = 1 + pick(8)
        bytes.insert(contentsOf: (0..<count).map { _ in random() }, at: pick(bytes.count + 1))
    }

    // A 2, 4 or 8-byte little-endian word over the bytes at a place in the input, or appended past its end.
    private mutating func put(_ value: UInt64, into bytes: inout [UInt8]) {
        let width = [2, 4, 8][pick(3)]
        let at = pick(bytes.count + 1)
        if bytes.count < at + width {
            bytes.append(contentsOf: [UInt8](repeating: 0, count: at + width - bytes.count))
        }
        for index in 0..<width {
            bytes[at + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
        }
    }
}
