extension StringProtocol {
    // `count` ASCII hex digits: Character.isHexDigit also takes the fullwidth forms.
    func isASCIIHex(count: Int, allowingUppercase: Bool) -> Bool {
        utf8.count == count
            && utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"): true
                case UInt8(ascii: "A")...UInt8(ascii: "F"): allowingUppercase
                default: false
                }
            }
    }
}
