import OSMatesTesting
import Testing

@Suite struct FuzzInputTests {
    @Test func readsLittleEndianIntegersFromTheFront() {
        var input = FuzzInput([1, 2, 3, 4, 5, 6, 7, 8, 9])
        #expect(input.integer(UInt16.self) == 0x0201)
        #expect(input.integer(UInt32.self) == 0x0605_0403)
        #expect(input.byte() == 7)
        #expect(input.remaining == 2)
    }

    @Test func readsZerosOnceExhausted() {
        var input = FuzzInput([0xFF])
        #expect(!input.isExhausted)
        #expect(input.byte() == 0xFF)
        #expect(input.isExhausted)
        #expect(input.byte() == 0)
        #expect(input.integer(UInt64.self) == 0)
        let flag = input.flag()
        #expect(!flag)
        #expect(input.choice(7) == 0)
        #expect(input.bytes(upTo: 16).isEmpty)
    }

    @Test(arguments: [1, 7, 256, 1000])
    func choosesInsideTheCount(_ count: Int) {
        var generator = SplitMix64(state: UInt64(count))
        for _ in 0..<1000 {
            var input = FuzzInput((0..<4).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            #expect((0..<count).contains(input.choice(count)))
        }
    }

    @Test func neverReadsBytesPastTheEnd() {
        var input = FuzzInput([0xFF, 0xFF, 1, 2, 3])
        #expect(input.bytes(upTo: 1000) == [1, 2, 3])
        #expect(input.isExhausted)
        var limited = FuzzInput([4, 0, 1, 2, 3, 4, 5])
        #expect(limited.bytes(upTo: 2) == [1, 2])
        #expect(limited.rest() == [3, 4, 5])
    }

    @Test func patchesOnlyInsideItsRegions() {
        var generator = SplitMix64(state: 7)
        let regions = [4..<8, 20..<30, 60..<80]
        for _ in 0..<1000 {
            var base = [UInt8](repeating: 0, count: 64)
            var input = FuzzInput((0..<64).map { _ in UInt8.random(in: 1 ... .max, using: &generator) })
            input.patch(&base, regions: regions)
            #expect(base.count == 64)
            for (index, byte) in base.enumerated() where !regions.contains(where: { $0.contains(index) }) {
                #expect(byte == 0, "byte \(index) outside the regions")
            }
        }
    }

    @Test func readsBackWhatAProgramWrote() {
        var program = FuzzProgram()
        program.integer(UInt32(0xDEAD_BEEF))
        program.choice(5, of: 7)
        program.choice(700, of: 1000)
        program.flag(true)
        program.bytes([9, 8, 7])
        program.patch(region: 1, of: 2, offset: 3, [0xAA, 0xBB])
        var input = FuzzInput(program.bytes)
        #expect(input.integer(UInt32.self) == 0xDEAD_BEEF)
        #expect(input.choice(7) == 5)
        #expect(input.choice(1000) == 700)
        let flag = input.flag()
        #expect(flag)
        #expect(input.bytes(upTo: 16) == [9, 8, 7])
        var base = [UInt8](repeating: 0, count: 16)
        input.patch(&base, regions: [0..<4, 8..<16])
        #expect(base == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xAA, 0xBB, 0, 0, 0])
    }
}
