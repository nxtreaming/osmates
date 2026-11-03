extension StringProtocol {
    // `count` ASCII hex digits: Character.isHexDigit also takes the fullwidth forms.
    public func isASCIIHex(count: Int, allowingUppercase: Bool) -> Bool {
        isASCIIHex(count: count...count, allowingUppercase: allowingUppercase)
    }

    public func isASCIIHex(count: ClosedRange<Int>, allowingUppercase: Bool) -> Bool {
        count.contains(utf8.count)
            && utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"): true
                case UInt8(ascii: "A")...UInt8(ascii: "F"): allowingUppercase
                default: false
                }
            }
    }
}
