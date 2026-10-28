import CryptoKit
import Foundation

// A guest program's output as asciicast v2, each stream decoded on its own and both filtered as the one stream a
// terminal reads (ADR-0101 point 7).
public struct AsciicastWriter: Sendable {
    public static let width = 80
    public static let height = 24
    public static let cutMarker = "output cut"

    private struct Header: Encodable {
        var height: Int
        var timestamp: Int64
        var title: String
        var version: Int
        var width: Int
    }

    // Where the terminal is among the strings it acts on, as a DEC parser takes them (ECMA-48 8.3.27, 8.3.89).
    private enum Strings: Sendable {
        case ground
        // An ESC whose meaning the next character gives.
        case escape
        // An OSC's opener as it came and its number so far, held until the number ends.
        case number(opener: [Unicode.Scalar], value: Int?)
        // A title, which stays up to its end.
        case kept
        // A string that is left out, up to its end; an OSC ends on BEL too.
        case dropped(osc: Bool)
        case droppedEscape
    }

    private struct Stream: Sendable {
        // The start of a UTF-8 sequence the chunk ended in.
        var carry: [UInt8] = []
        var lastWasCarriageReturn = false
    }

    private static let escape: Unicode.Scalar = "\u{1B}"
    private static let bell: Unicode.Scalar = "\u{07}"
    private static let delete: Unicode.Scalar = "\u{7F}"
    private static let stringTerminator: Unicode.Scalar = "\u{9C}"
    private static let operatingSystemCommand: Unicode.Scalar = "\u{9D}"
    // DCS, SOS, PM and APC, in their C1 forms and as the character after ESC.
    private static let droppedOpeners: Set<Unicode.Scalar> = ["\u{90}", "\u{98}", "\u{9E}", "\u{9F}"]
    private static let droppedAfterEscape: Set<Unicode.Scalar> = ["P", "X", "^", "_"]
    // CAN and SUB end a string, as terminals take them.
    private static let cancels: Set<Unicode.Scalar> = ["\u{18}", "\u{1A}"]
    // What a terminal skips inside a string: C0 controls but BEL, CAN, SUB and ESC.
    private static let skipped = Set(
        (UInt8(0x00)...0x1F).filter { ![0x07, 0x18, 0x1A, 0x1B].contains($0) }.map { Unicode.Scalar($0) })
    // Titles; every other OSC can reach the clipboard or the Mac in some terminal (OSC 52, 5522, 1337).
    private static let keptNumbers: Set<Int> = [0, 1, 2]
    private static let largestNumber = 1 << 20

    public let start: Date
    public let title: String
    public let limit: UInt64
    public private(set) var seen: UInt64 = 0
    public private(set) var kept: UInt64 = 0
    public private(set) var removed = 0
    public private(set) var isCut = false
    private var streams: [GuestOutputStream: Stream] = [:]
    private var strings = Strings.ground
    private var digest = SHA256()

    public init(start: Date, title: String, limit: UInt64 = RecordingLimits().cast) {
        self.start = start
        self.title = title
        self.limit = limit
    }

    public var sha256: String {
        digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public mutating func header() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = Header(
            height: Self.height, timestamp: Int64(start.timeIntervalSince1970.rounded(.down)), title: title,
            version: 2, width: Self.width)
        return keep((try? encoder.encode(header)).map { $0 + Data([0x0A]) } ?? Data())
    }

    // An `o` event, or nil when nothing of the chunk shows yet or the cast was cut; past `limit` one `m` event says so.
    public mutating func output(_ bytes: Data, from stream: GuestOutputStream, at seconds: Double) -> Data? {
        seen += UInt64(bytes.count)
        guard !isCut else { return nil }
        var state = streams[stream] ?? Stream()
        let text = Self.text(of: bytes, in: &state, strings: &strings, removed: &removed)
        streams[stream] = state
        guard !text.isEmpty else { return nil }
        let event = Self.event(seconds, "o", text)
        guard kept + UInt64(event.count) <= limit else {
            isCut = true
            return keep(Self.event(seconds, "m", Self.cutMarker))
        }
        return keep(event)
    }

    // An unfinished UTF-8 sequence goes first as U+FFFD. A held ESC or an OSC that never ended shows nothing, so it is
    // not written: it would join whatever the terminal reads next.
    public mutating func end(_ text: String, at seconds: Double) -> Data {
        var held: [Unicode.Scalar] = []
        for stream in GuestOutputStream.allCases where streams[stream]?.carry.isEmpty == false {
            held += Self.filter("\u{FFFD}", in: &strings, removed: &removed)
        }
        if case .number = strings {
            removed += 1
        }
        streams = [:]
        strings = .ground
        var data = Data()
        if !held.isEmpty, !isCut {
            var shown = ""
            shown.unicodeScalars.append(contentsOf: held)
            data += keep(Self.event(seconds, "o", shown))
        }
        let marker = removed > 0 ? "\(text), \(removed) control strings left out" : text
        return data + keep(Self.event(seconds, "m", marker))
    }

    // An `m` event for a cast whose writer is gone, as one a crash left open.
    public static func marker(_ text: String, at seconds: Double) -> Data {
        event(seconds, "m", text)
    }

    private mutating func keep(_ data: Data) -> Data {
        kept += UInt64(data.count)
        digest.update(data: data)
        return data
    }

    private static func event(_ seconds: Double, _ code: String, _ text: String) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let time = (max(seconds, 0) * 1_000_000).rounded() / 1_000_000
        guard let time = try? encoder.encode(time), let code = try? encoder.encode(code),
            let text = try? encoder.encode(text)
        else { return Data() }
        return Data("[".utf8) + time + Data(",".utf8) + code + Data(",".utf8) + text + Data("]\n".utf8)
    }

    // A trailing sequence that may still complete waits for the stream's next chunk; an invalid byte becomes U+FFFD.
    private static func text(of bytes: Data, in stream: inout Stream, strings: inout Strings, removed: inout Int)
        -> String
    {
        var data = stream.carry + Array(bytes)
        stream.carry = incompleteTail(of: data)
        data.removeLast(stream.carry.count)
        var text = ""
        for scalar in String(decoding: data, as: UTF8.self).unicodeScalars {
            for kept in filter(scalar, in: &strings, removed: &removed) {
                // The guest program has no terminal, so ONLCR is applied here.
                if kept == "\n", !stream.lastWasCarriageReturn {
                    text.unicodeScalars.append("\r")
                }
                text.unicodeScalars.append(kept)
                stream.lastWasCarriageReturn = kept == "\r"
            }
        }
        return text
    }

    private static func incompleteTail(of data: [UInt8]) -> [UInt8] {
        guard !data.isEmpty else { return [] }
        for back in 1...min(3, data.count) {
            let byte = data[data.count - back]
            guard byte & 0xC0 == 0x80 else {
                let length =
                    byte & 0xE0 == 0xC0 ? 2 : byte & 0xF0 == 0xE0 ? 3 : byte & 0xF8 == 0xF0 ? 4 : 1
                return length > back ? Array(data.suffix(back)) : []
            }
        }
        return []
    }

    // What of a scalar reaches the cast: nothing while a string waits or is left out. An ESC is written only with an
    // ASCII character that ends the escape, so the terminal never holds one the filter does not.
    private static func filter(_ scalar: Unicode.Scalar, in state: inout Strings, removed: inout Int)
        -> [Unicode.Scalar]
    {
        switch state {
        case .ground:
            return opens(scalar, in: &state, removed: &removed) ? [] : [scalar]
        case .kept:
            if opens(scalar, in: &state, removed: &removed) {
                return []
            }
            if scalar == bell || scalar == stringTerminator || cancels.contains(scalar) {
                state = .ground
            }
            return [scalar]
        case .escape:
            if scalar == "]" {
                state = .number(opener: [escape, scalar], value: nil)
                return []
            }
            if droppedAfterEscape.contains(scalar) {
                removed += 1
                state = .dropped(osc: false)
                return []
            }
            // A second ESC starts the sequence again, and a C0 control acts without ending it.
            if scalar == escape {
                return []
            }
            if cancels.contains(scalar) {
                state = .ground
                return [scalar]
            }
            if scalar.value < 0x20 || scalar == delete {
                return [scalar]
            }
            state = .ground
            // Terminals differ on what follows ESC beyond ASCII, so the ESC is left out.
            if !scalar.isASCII {
                return filter(scalar, in: &state, removed: &removed)
            }
            return [escape, scalar]
        case .number(let opener, let value):
            if ("0"..."9").contains(scalar) {
                let digit = Int(scalar.value) - 0x30
                state = .number(opener: opener, value: min((value ?? 0) * 10 + digit, largestNumber))
                return []
            }
            if skipped.contains(scalar) {
                return []
            }
            // A number as an integer, as terminals read it, so 052 is 52.
            if scalar == ";", let value, keptNumbers.contains(value) {
                state = .kept
                return opener + String(value).unicodeScalars + [scalar]
            }
            removed += 1
            state = .dropped(osc: true)
            return filter(scalar, in: &state, removed: &removed)
        case .dropped(let osc):
            if scalar == escape {
                state = .droppedEscape
            } else if scalar == stringTerminator || (osc && scalar == bell) || cancels.contains(scalar) {
                state = .ground
            }
            return []
        case .droppedEscape:
            // ESC \ is ST; ESC and anything else ends the string and starts a sequence.
            if scalar == "\\" {
                state = .ground
                return []
            }
            state = .escape
            return filter(scalar, in: &state, removed: &removed)
        }
    }

    // ESC and the C1 openers act wherever the terminal is, but in a string left out.
    private static func opens(_ scalar: Unicode.Scalar, in state: inout Strings, removed: inout Int) -> Bool {
        if scalar == escape {
            state = .escape
        } else if scalar == operatingSystemCommand {
            state = .number(opener: [scalar], value: nil)
        } else if droppedOpeners.contains(scalar) {
            removed += 1
            state = .dropped(osc: false)
        } else {
            return false
        }
        return true
    }
}
