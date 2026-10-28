import Foundation

// What an image looks like inside text: a data URL, SVG, the ASCII headers of GIF, PDF and ISO BMFF images, and any
// binary header inside base64 (ADR-0100 point 10).
public enum ImageMarkers {
    public static let shortestRun = 64

    // An entry is UTF-8 without NUL, so binary headers can only appear decoded.
    public static func finding(inLine line: Substring) -> String? {
        let lowered = line.lowercased()
        if let range = lowered.range(of: "data:image/") {
            let subtype = lowered[range.upperBound...].prefix { $0.isLetter || $0.isNumber || "+-.".contains($0) }
            return dataURLFormats[String(subtype)] ?? "a data URL image"
        }
        if lowered.contains("<svg") { return "SVG" }
        if line.contains("GIF87a") || line.contains("GIF89a") { return "GIF" }
        if line.contains("%PDF-") { return "PDF" }
        if let format = isoBrand(in: Array(line.utf8)) { return format }
        for run in base64Runs(in: Array(line.utf8)) {
            if let format = findingDecoded(run) { return format }
        }
        return nil
    }

    // Lines of a .log or .txt entry; one that matches is replaced and counted.
    public static func cleaned(lines text: String) -> (text: String, replaced: [String: Int]) {
        replacing(text) { "[line left out: looked like \($0)]" }
    }

    // Lines of a .jsonl entry; one that matches becomes an object that says so.
    public static func cleanedJSONLines(_ text: String) -> (text: String, replaced: [String: Int]) {
        replacing(text) { #"{"leftOut":"looked like \#($0)"}"# }
    }

    // A string of a JSON entry, before it is encoded.
    public static func cleaned(string: String, counting replaced: inout [String: Int]) -> String {
        guard let format = findings(in: string.split(separator: "\n", omittingEmptySubsequences: false)).first?.format
        else { return string }
        replaced[format, default: 0] += 1
        return "[left out: looked like \(format)]"
    }

    private static func replacing(_ text: String, with note: (String) -> String) -> (String, [String: Int]) {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let found = findings(in: lines)
        guard !found.isEmpty else { return (text, [:]) }
        var replaced: [String: Int] = [:]
        for (range, format) in found {
            replaced[format, default: 0] += 1
            for index in range {
                lines[index] = Substring(note(format))
            }
        }
        return (lines.joined(separator: "\n"), replaced)
    }

    // Lines that look like an image, each once: a line by itself, or wrapped base64 decoded whole, as `base64` writes it
    // 76 characters a line, with the end of the line before it when the header is there.
    static func findings(in lines: [Substring]) -> [(lines: Range<Int>, format: String)] {
        var found: [(lines: Range<Int>, format: String)] = []
        var covered = IndexSet()
        for block in wrappedBase64(lines) {
            let run = standardAlphabet(block.flatMap { body(of: lines[$0])?.filter { $0 != UInt8(ascii: "=") } ?? [] })
            var match = findingDecoded(run).map { (lines: block, format: $0) }
            // A header on a line that starts with other text.
            if match == nil, block.lowerBound > 0, let tail = trailingRun(of: lines[block.lowerBound - 1]) {
                match = findingDecoded(standardAlphabet(tail) + run).map {
                    (lines: (block.lowerBound - 1)..<block.upperBound, format: $0)
                }
            }
            if let match {
                found.append(match)
                covered.insert(integersIn: match.lines)
            }
        }
        for (index, line) in lines.enumerated() where !covered.contains(index) {
            if let format = finding(inLine: line) {
                found.append((index..<(index + 1), format))
            }
        }
        return found.sorted { $0.lines.lowerBound < $1.lines.lowerBound }
    }

    // Two or more lines of nothing but base64, each as long as the first and at least `shortestRun`, but the last.
    private static func wrappedBase64(_ lines: [Substring]) -> [Range<Int>] {
        var blocks: [Range<Int>] = []
        var start = 0
        while start < lines.count {
            guard let first = body(of: lines[start]), first.count >= shortestRun, first.last != UInt8(ascii: "=")
            else {
                start += 1
                continue
            }
            var end = start + 1
            while end < lines.count, let next = body(of: lines[end]), next.count <= first.count {
                end += 1
                if next.count < first.count || next.last == UInt8(ascii: "=") { break }
            }
            if end - start >= 2 {
                blocks.append(start..<end)
            }
            start = end
        }
        return blocks
    }

    // A line's bytes without the spaces around them, when they are all base64 with at most two `=` at the end.
    private static func body(of line: Substring) -> [UInt8]? {
        let bytes = Array(
            line.utf8.drop { $0 == 0x20 || $0 == 0x09 }.reversed().drop { $0 == 0x20 || $0 == 0x09 }
                .reversed())
        let padding = bytes.reversed().prefix { $0 == UInt8(ascii: "=") }.count
        guard !bytes.isEmpty, padding <= 2, bytes.dropLast(padding).allSatisfy(isBase64) else { return nil }
        return bytes
    }

    private static func trailingRun(of line: Substring) -> [UInt8]? {
        let bytes = Array(line.utf8.reversed().drop { $0 == 0x20 || $0 == 0x09 })
        let run = Array(bytes.prefix(while: isBase64).reversed())
        return run.isEmpty ? nil : run
    }

    private static func standardAlphabet(_ run: [UInt8]) -> [UInt8] {
        run.map { byte in
            switch byte {
            case UInt8(ascii: "-"): UInt8(ascii: "+")
            case UInt8(ascii: "_"): UInt8(ascii: "/")
            default: byte
            }
        }
    }

    // The binary headers, anywhere in the bytes.
    public static func finding(inBytes bytes: some Collection<UInt8>) -> String? {
        let data = Array(bytes)
        guard data.count >= 4 else { return nil }
        for index in data.indices {
            if let format = header(in: data, at: index) { return format }
        }
        return nil
    }

    private static let signatures: [(format: String, bytes: [UInt8])] = [
        ("PNG", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        ("GIF", Array("GIF87a".utf8)), ("GIF", Array("GIF89a".utf8)),
        ("TIFF", [0x49, 0x49, 0x2A, 0x00]), ("TIFF", [0x4D, 0x4D, 0x00, 0x2A]),
        ("JPEG 2000", [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A]),
        ("JPEG XL", [0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]),
        ("QOI", Array("qoif".utf8)),
        ("PSD", Array("8BPS".utf8) + [0x00, 0x01]),
        ("OpenEXR", [0x76, 0x2F, 0x31, 0x01]),
        ("PDF", Array("%PDF-".utf8)),
    ]

    private static let dataURLFormats = [
        "png": "PNG", "jpeg": "JPEG", "jpg": "JPEG", "gif": "GIF", "webp": "WebP", "tiff": "TIFF", "bmp": "BMP",
        "svg+xml": "SVG", "heic": "HEIF", "heif": "HEIF", "avif": "AVIF", "jxl": "JPEG XL", "jp2": "JPEG 2000",
        "x-icon": "ICO", "vnd.microsoft.icon": "ICO",
    ]

    // The first byte of every header looked for.
    private static let firstBytes = Set<UInt8>([
        0x89, 0x47, 0x49, 0x4D, 0x00, 0x71, 0x38, 0x76, 0x25, 0xFF, 0x52, 0x42, 0x69, 0x66,
    ])

    private static let brands: [String: String] = [
        "heic": "HEIF", "heix": "HEIF", "hevc": "HEIF", "hevx": "HEIF", "mif1": "HEIF", "msf1": "HEIF",
        "avif": "AVIF", "avis": "AVIF",
    ]

    private static func header(in data: [UInt8], at index: Int) -> String? {
        guard firstBytes.contains(data[index]) else { return nil }
        let rest = data.count - index
        for signature in signatures where rest >= signature.bytes.count {
            if data[index..<(index + signature.bytes.count)].elementsEqual(signature.bytes) {
                return signature.format
            }
        }
        // FF D8 FF and a marker byte.
        if rest >= 4, data[index] == 0xFF, data[index + 1] == 0xD8, data[index + 2] == 0xFF,
            (0xC0...0xFE).contains(data[index + 3])
        {
            return "JPEG"
        }
        if rest >= 12, data[index..<(index + 4)].elementsEqual("RIFF".utf8),
            data[(index + 8)..<(index + 12)].elementsEqual("WEBP".utf8)
        {
            return "WebP"
        }
        // BM, a size, two reserved words of zero and a pixel offset within a header and a 256-colour palette.
        if rest >= 14, data[index] == 0x42, data[index + 1] == 0x4D,
            data[(index + 6)..<(index + 10)].allSatisfy({ $0 == 0 })
        {
            let offset = (0..<4).reduce(0) { $0 | Int(data[index + 10 + $1]) << ($1 * 8) }
            if (26...1078).contains(offset) { return "BMP" }
        }
        // icns and its big-endian length, which covers at least its own header.
        if rest >= 8, data[index..<(index + 4)].elementsEqual("icns".utf8) {
            let length = (0..<4).reduce(0) { $0 << 8 | Int(data[index + 4 + $1]) }
            if length >= 8 { return "ICNS" }
        }
        if rest >= 8, data[index..<(index + 4)].elementsEqual("ftyp".utf8),
            let format = brands[String(decoding: data[(index + 4)..<(index + 8)], as: UTF8.self)]
        {
            return format
        }
        return nil
    }

    private static func isoBrand(in bytes: [UInt8]) -> String? {
        let ftyp = Array("ftyp".utf8)
        guard bytes.count >= 8 else { return nil }
        for index in 0...(bytes.count - 8) where bytes[index..<(index + 4)].elementsEqual(ftyp) {
            if let format = brands[String(decoding: bytes[(index + 4)..<(index + 8)], as: UTF8.self)] {
                return format
            }
        }
        return nil
    }

    private static func isBase64(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "-"),
            UInt8(ascii: "_"):
            true
        default: false
        }
    }

    // Runs of base64 or base64url of at least `shortestRun` characters, the URL alphabet mapped to the standard one.
    private static func base64Runs(in bytes: [UInt8]) -> [[UInt8]] {
        var runs: [[UInt8]] = []
        var start: Int?
        for index in 0...bytes.count {
            let inRun = index < bytes.count && isBase64(bytes[index])
            if inRun, start == nil {
                start = index
            } else if !inRun, let begin = start {
                if index - begin >= shortestRun {
                    runs.append(standardAlphabet(Array(bytes[begin..<index])))
                }
                start = nil
            }
        }
        return runs
    }

    // Each of the four alignments decoded in full.
    private static func findingDecoded(_ run: [UInt8]) -> String? {
        for offset in 0..<4 where run.count - offset >= shortestRun - 3 {
            let usable = (run.count - offset) / 4 * 4
            let slice = Data(run[offset..<(offset + usable)])
            if let decoded = Data(base64Encoded: slice), let format = finding(inBytes: decoded) {
                return format
            }
        }
        return nil
    }
}
