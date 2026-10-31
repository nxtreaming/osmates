import OSMatesDomain

// keyboard/layout's answers for Windows' French (0000040C), US-International (00020409) and US (00000409) keyboards, as
// ToUnicodeEx gives them: per scan code its VK, then what it types alone, with Shift, with AltGr and with both; a
// trailing "*" marks a dead key's spacing form.
public enum GuestKeyboardLayoutSamples {
    typealias Row = (scan: UInt16, vk: UInt8, plain: String?, shift: String?, altgr: String?, both: String?)

    public static let french = layout("040C040C", frenchRows)
    public static let usInternational = layout("F0010409", usInternationalRows)
    public static let us = layout("04090409", usRows)

    static func layout(_ identifier: String, _ rows: [Row]) -> GuestKeyboardLayout {
        guard let layout = GuestKeyboardLayout(layout: identifier, keys: entries(rows)) else {
            preconditionFailure("the \(identifier) sample is not a layout")
        }
        return layout
    }

    static func entries(_ rows: [Row]) -> [GuestKeyboardLayout.Entry] {
        rows.flatMap { row in
            [(row.plain, false, false), (row.shift, true, false), (row.altgr, false, true), (row.both, true, true)]
                .compactMap { text, shift, altgr in
                    guard let text else { return nil }
                    let dead = text.count == 2 && text.hasSuffix("*")
                    return GuestKeyboardLayout.Entry(
                        scan: row.scan, vk: row.vk, shift: shift, altgr: altgr,
                        text: dead ? String(text.prefix(1)) : text,
                        dead: dead)
                }
        }
    }

    static let letters: [(UInt16, Character)] =
        Array(zip([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19] as [UInt16], "qwertyuiop"))
        + Array(zip([0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26] as [UInt16], "asdfghjkl"))
        + Array(zip([0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32] as [UInt16], "zxcvbnm"))

    static func letterRows(_ letters: [(UInt16, Character)], altgr: [UInt16: String] = [:]) -> [Row] {
        letters.map { scan, letter in
            (scan, letter.uppercased().utf8.first ?? 0, String(letter), letter.uppercased(), altgr[scan], nil)
        }
    }

    static let usSymbols: [Row] = [
        (0x02, 0x31, "1", "!", nil, nil), (0x03, 0x32, "2", "@", nil, nil), (0x04, 0x33, "3", "#", nil, nil),
        (0x05, 0x34, "4", "$", nil, nil), (0x06, 0x35, "5", "%", nil, nil), (0x07, 0x36, "6", "^", nil, nil),
        (0x08, 0x37, "7", "&", nil, nil), (0x09, 0x38, "8", "*", nil, nil), (0x0A, 0x39, "9", "(", nil, nil),
        (0x0B, 0x30, "0", ")", nil, nil), (0x0C, 0xBD, "-", "_", nil, nil), (0x0D, 0xBB, "=", "+", nil, nil),
        (0x1A, 0xDB, "[", "{", nil, nil), (0x1B, 0xDD, "]", "}", nil, nil), (0x27, 0xBA, ";", ":", nil, nil),
        (0x28, 0xDE, "'", "\"", nil, nil), (0x29, 0xC0, "`", "~", nil, nil), (0x2B, 0xDC, "\\", "|", nil, nil),
        (0x33, 0xBC, ",", "<", nil, nil), (0x34, 0xBE, ".", ">", nil, nil), (0x35, 0xBF, "/", "?", nil, nil),
        (0x39, 0x20, " ", " ", nil, nil),
    ]

    static let usRows: [Row] = letterRows(letters) + usSymbols

    // ' " ` ~ ^ are dead; AltGr gives é, ß and the like.
    static let usInternationalRows: [Row] =
        letterRows(
            letters,
            altgr: [
                0x10: "ä", 0x11: "å", 0x12: "é", 0x15: "ü", 0x16: "ú", 0x17: "í", 0x18: "ó", 0x19: "ö", 0x1E: "á",
                0x1F: "ß", 0x2C: "æ", 0x31: "ñ",
            ])
        + usSymbols.map { row in
            switch row.scan {
            case 0x07: (row.scan, row.vk, row.plain, "^*", "¼", nil)
            case 0x28: (row.scan, row.vk, "'*", "\"*", "´", "¨")
            case 0x29: (row.scan, row.vk, "`*", "~*", nil, nil)
            default: row
            }
        }

    // AZERTY: A and Q, Z and W, M where US has ;, digits with Shift, AltGr on the top row.
    static let frenchRows: [Row] = [
        (0x02, 0x31, "&", "1", nil, nil), (0x03, 0x32, "é", "2", "~*", nil), (0x04, 0x33, "\"", "3", "#", nil),
        (0x05, 0x34, "'", "4", "{", nil), (0x06, 0x35, "(", "5", "[", nil), (0x07, 0x36, "-", "6", "|", nil),
        (0x08, 0x37, "è", "7", "`*", nil), (0x09, 0x38, "_", "8", "\\", nil), (0x0A, 0x39, "ç", "9", "^", nil),
        (0x0B, 0x30, "à", "0", "@", nil), (0x0C, 0xDB, ")", "°", "]", nil), (0x0D, 0xBB, "=", "+", "}", nil),
        (0x10, 0x41, "a", "A", nil, nil), (0x11, 0x5A, "z", "Z", nil, nil), (0x12, 0x45, "e", "E", "€", nil),
        (0x13, 0x52, "r", "R", nil, nil), (0x14, 0x54, "t", "T", nil, nil), (0x15, 0x59, "y", "Y", nil, nil),
        (0x16, 0x55, "u", "U", nil, nil), (0x17, 0x49, "i", "I", nil, nil), (0x18, 0x4F, "o", "O", nil, nil),
        (0x19, 0x50, "p", "P", nil, nil), (0x1A, 0xDD, "^*", "¨*", nil, nil), (0x1B, 0xBA, "$", "£", "¤", nil),
        (0x1E, 0x51, "q", "Q", nil, nil), (0x1F, 0x53, "s", "S", nil, nil), (0x20, 0x44, "d", "D", nil, nil),
        (0x21, 0x46, "f", "F", nil, nil), (0x22, 0x47, "g", "G", nil, nil), (0x23, 0x48, "h", "H", nil, nil),
        (0x24, 0x4A, "j", "J", nil, nil), (0x25, 0x4B, "k", "K", nil, nil), (0x26, 0x4C, "l", "L", nil, nil),
        (0x27, 0x4D, "m", "M", nil, nil), (0x28, 0xC0, "ù", "%", nil, nil), (0x29, 0xDE, "²", nil, nil, nil),
        (0x2B, 0xDC, "*", "µ", nil, nil), (0x2C, 0x57, "w", "W", nil, nil), (0x2D, 0x58, "x", "X", nil, nil),
        (0x2E, 0x43, "c", "C", nil, nil), (0x2F, 0x56, "v", "V", nil, nil), (0x30, 0x42, "b", "B", nil, nil),
        (0x31, 0x4E, "n", "N", nil, nil), (0x32, 0xBC, ",", "?", nil, nil), (0x33, 0xBE, ";", ".", nil, nil),
        (0x34, 0xBF, ":", "/", nil, nil), (0x35, 0xDF, "!", "§", nil, nil), (0x39, 0x20, " ", " ", nil, nil),
        (0x56, 0xE2, "<", ">", nil, nil),
    ]
}
