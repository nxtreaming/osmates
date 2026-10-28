// An input the corpus starts from, written as `seed-<label>`.
public struct FuzzSeed: Sendable {
    public var label: String
    public var bytes: [UInt8]

    public init(_ label: String, _ bytes: [UInt8]) {
        self.label = label
        self.bytes = bytes
    }
}

// A parser of untrusted bytes as the threat model's table names it (ADR-0103).
public struct FuzzTarget: Sendable {
    public var name: String
    public var maximumSize: Int
    // Nil takes the campaign's.
    public var inputLimit: Duration?
    // Mutations `make test` runs after the corpus.
    public var testMutations: Int
    // Values the mutator writes into inputs, such as the ends of the target's guest RAM.
    public var words: [UInt64]
    public var tokens: [[UInt8]]
    public var seeds: [FuzzSeed]
    // The shape of libFuzzer's LLVMFuzzerTestOneInput (ADR-0103).
    public var run: @Sendable (UnsafeRawBufferPointer) -> Void

    public init(
        name: String, maximumSize: Int, inputLimit: Duration? = nil, testMutations: Int = 400, words: [UInt64] = [],
        tokens: [[UInt8]] = [], seeds: [FuzzSeed], run: @escaping @Sendable (UnsafeRawBufferPointer) -> Void
    ) {
        self.name = name
        self.maximumSize = maximumSize
        self.inputLimit = inputLimit
        self.testMutations = testMutations
        self.words = words
        self.tokens = tokens
        self.seeds = seeds
        self.run = run
    }
}
