import Foundation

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

extension Sequence where Element == UInt8 {
    // Lowercase hexadecimal, two digits a byte.
    public var hexText: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

extension Data {
    public init?(hex text: String, count: Int) {
        guard text.isASCIIHex(count: count * 2, allowingUppercase: false) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        var index = text.utf8.startIndex
        while index < text.utf8.endIndex {
            let next = text.utf8.index(index, offsetBy: 2)
            guard let digits = String(text.utf8[index..<next]), let byte = UInt8(digits, radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
