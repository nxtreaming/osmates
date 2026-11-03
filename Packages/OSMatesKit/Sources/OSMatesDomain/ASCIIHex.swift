extension StringProtocol {
    // `count` ASCII hex digits: Character.isHexDigit also takes the fullwidth forms, and init?(_:radix:) a sign.
    public func isASCIIHex(count: Int, allowingUppercase: Bool) -> Bool {
        isASCIIHex(count: count...count, allowingUppercase: allowingUppercase)
    }

    public func isASCIIHex(count: some RangeExpression<Int>, allowingUppercase: Bool) -> Bool {
        count.contains(utf8.count)
            && utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"): true
                case UInt8(ascii: "A")...UInt8(ascii: "F"): allowingUppercase
                default: false
                }
            }
    }

    // One or more ASCII digits of `radix`, 2 to 10: init?(_:radix:) also takes a sign, and -0 as zero.
    public func isASCIIDigits(radix: Int = 10) -> Bool {
        precondition((2...10).contains(radix))
        let digits = UInt8(ascii: "0")..<UInt8(ascii: "0") + UInt8(radix)
        return !utf8.isEmpty && utf8.allSatisfy(digits.contains)
    }
}
