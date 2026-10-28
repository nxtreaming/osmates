import OSMatesTesting
import Testing

@Suite struct FuzzMutatorTests {
    static let base: [UInt8] = Array(0..<64)

    @Test func aSeedGivesTheSameOutputs() {
        var first = FuzzMutator(seed: 42, maximumSize: 256)
        var second = FuzzMutator(seed: 42, maximumSize: 256)
        let outputs = (0..<1000).map { _ in first.mutate(Self.base) }
        #expect((0..<1000).map { _ in second.mutate(Self.base) } == outputs)
        var other = FuzzMutator(seed: 43, maximumSize: 256)
        #expect((0..<1000).map { _ in other.mutate(Self.base) } != outputs)
    }

    @Test func everyOutputFitsTheMaximumSize() {
        var mutator = FuzzMutator(seed: 1, maximumSize: 70, tokens: [Array(repeating: 0xEE, count: 40)])
        var input = Self.base
        for _ in 0..<10_000 {
            input = mutator.mutate(input, splicing: Self.base)
            #expect(!input.isEmpty && input.count <= 70)
        }
    }

    @Test func drawsEveryOperator() {
        var mutator = FuzzMutator(seed: 2, maximumSize: 256)
        var drawn: Set<String> = []
        for _ in 0..<10_000 {
            drawn.insert("\(mutator.draw())")
        }
        #expect(drawn == Set(FuzzMutator.Operator.allCases.map { "\($0)" }))
    }

    @Test func putsTheTargetsWordsAndTokens() {
        let word: UInt64 = 0xFFFF_FFFF_FFFF_FFC0
        let token: [UInt8] = Array("USBC".utf8)
        var mutator = FuzzMutator(seed: 3, maximumSize: 256, words: [word], tokens: [token])
        let wordBytes = withUnsafeBytes(of: word.littleEndian, Array.init)
        var sawWord = false
        var sawToken = false
        for _ in 0..<1000 {
            let output = mutator.mutate(Self.base)
            sawWord = sawWord || contains(output, wordBytes)
            sawToken = sawToken || contains(output, token)
        }
        #expect(sawWord)
        #expect(sawToken)
    }

    @Test func aSpliceCarriesBytesOfTheOther() {
        var mutator = FuzzMutator(seed: 4, maximumSize: 256)
        let other = [UInt8](repeating: 0xAB, count: 32)
        for _ in 0..<100 {
            var bytes = [UInt8](repeating: 0, count: 32)
            mutator.apply(.splice, to: &bytes, other: other)
            #expect(bytes.contains(0xAB))
        }
    }

    func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        guard bytes.count >= part.count else { return false }
        return (0...bytes.count - part.count).contains { Array(bytes[$0..<$0 + part.count]) == part }
    }
}
