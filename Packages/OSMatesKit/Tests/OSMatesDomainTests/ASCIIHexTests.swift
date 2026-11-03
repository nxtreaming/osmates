import OSMatesDomain
import Testing

// What parsers of outside text check before an integer initializer, which takes a sign (roadmap FX-118, FX-125).
@Suite struct ASCIIHexTests {
    @Test func takesDigitsOfTheRadixAlone() {
        #expect("0123456789".isASCIIDigits() && "0755".isASCIIDigits(radix: 8) && "01".isASCIIDigits(radix: 2))
        #expect(!"0758".isASCIIDigits(radix: 8) && !"012".isASCIIDigits(radix: 2))
        for text in ["", "+1", "-0", "1 ", " 1", "\u{FF11}", "\u{0663}", "0x1"] {
            #expect(!text.isASCIIDigits(), "\(text)")
        }
    }

    @Test func takesHexDigitsInACountOrARange() {
        #expect("00ff".isASCIIHex(count: 4, allowingUppercase: false))
        #expect(!"00FF".isASCIIHex(count: 4, allowingUppercase: false))
        #expect("00FF".isASCIIHex(count: 4, allowingUppercase: true))
        #expect("000000012ab".isASCIIHex(count: 1..., allowingUppercase: true))
        #expect(!"123456789".isASCIIHex(count: 1...8, allowingUppercase: true))
        for text in ["", "+f", "-0", "f+", "\u{FF46}"] {
            #expect(!text.isASCIIHex(count: 1..., allowingUppercase: true), "\(text)")
        }
    }
}
