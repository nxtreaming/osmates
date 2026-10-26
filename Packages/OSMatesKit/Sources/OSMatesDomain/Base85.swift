// git's base85 (base85.c), which a binary patch's lines are in: each line starts with its byte count, 'A' to 'Z' for 1
// to 26 and 'a' to 'z' for 27 to 52, then the bytes four at a time as five characters.
public enum Base85 {
    static let alphabet = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~".utf8)
    public static let lineBytes = 52

    // A last group of fewer than four bytes is padded with zeros, as git pads it.
    public static func encode(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var encoded: [UInt8] = []
        encoded.reserveCapacity((bytes.count + 3) / 4 * 5)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            var value: UInt32 = 0
            for shift in stride(from: 24, through: 0, by: -8) {
                if index < bytes.endIndex {
                    value |= UInt32(bytes[index]) << UInt32(shift)
                    index += 1
                }
            }
            var group = [UInt8](repeating: 0, count: 5)
            for position in stride(from: 4, through: 0, by: -1) {
                group[position] = alphabet[Int(value % 85)]
                value /= 85
            }
            encoded += group
        }
        return encoded
    }

    // The lines of a binary hunk's data, each ended by a newline.
    public static func lines(_ bytes: [UInt8]) -> [UInt8] {
        var text: [UInt8] = []
        var start = 0
        while start < bytes.count {
            let end = min(start + lineBytes, bytes.count)
            let count = end - start
            text.append(count <= 26 ? UInt8(ascii: "A") + UInt8(count - 1) : UInt8(ascii: "a") + UInt8(count - 27))
            text += encode(bytes[start..<end])
            text.append(UInt8(ascii: "\n"))
            start = end
        }
        return text
    }
}
