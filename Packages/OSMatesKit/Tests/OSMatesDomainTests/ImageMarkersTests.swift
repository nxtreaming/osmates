import Foundation
import Testing

@testable import OSMatesDomain

// What an image looks like inside text: ASCII headers and markers, and binary headers inside base64 (ADR-0100 point 10).
@Suite struct ImageMarkersTests {
    // A fixed generator, so the random runs are the same each run.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    static func noise(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix(state: seed)
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    static func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    // The first bytes of real files of each format.
    static let headers: [(String, [UInt8])] = [
        ("PNG", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D] + Array("IHDR".utf8)),
        ("JPEG", [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10] + Array("JFIF".utf8) + [0]),
        ("JPEG", [0xFF, 0xD8, 0xFF, 0xE1, 0x1C, 0x45] + Array("Exif".utf8) + [0, 0]),
        ("GIF", Array("GIF89a".utf8) + [0x10, 0, 0x10, 0]),
        ("WebP", Array("RIFF".utf8) + [0x24, 0x08, 0, 0] + Array("WEBPVP8 ".utf8)),
        ("TIFF", [0x49, 0x49, 0x2A, 0x00, 0x08, 0, 0, 0]),
        ("TIFF", [0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 0x08]),
        ("BMP", Array("BM".utf8) + [0x46, 0, 0, 0, 0, 0, 0, 0, 0x36, 0, 0, 0, 0x28, 0, 0, 0]),
        ("ICNS", Array("icns".utf8) + be32(0x2A00) + Array("ic07".utf8)),
        ("HEIF", be32(0x18) + Array("ftypheic".utf8) + [0, 0, 0, 0] + Array("mif1heic".utf8)),
        ("AVIF", be32(0x1C) + Array("ftypavif".utf8) + [0, 0, 0, 0] + Array("avifmif1".utf8)),
        ("JPEG 2000", [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A]),
        ("JPEG XL", [0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]),
        ("QOI", Array("qoif".utf8) + be32(64) + be32(64) + [4, 0]),
        ("PSD", Array("8BPS".utf8) + [0x00, 0x01, 0, 0, 0, 0, 0, 0]),
        ("OpenEXR", [0x76, 0x2F, 0x31, 0x01, 0x02, 0, 0, 0]),
        ("PDF", Array("%PDF-1.7\n".utf8)),
    ]

    static func found(_ line: String) -> String? {
        ImageMarkers.finding(inLine: line[...])
    }

    @Test func findsTheASCIIMarkersInALine() {
        #expect(Self.found("img src=\"data:image/png;base64,iVBOR\"") == "PNG")
        #expect(Self.found("an icon: DATA:IMAGE/x-unknown,abc") == "a data URL image")
        #expect(Self.found("<SVG xmlns=\"http://www.w3.org/2000/svg\">") == "SVG")
        #expect(Self.found("magic GIF89a here") == "GIF")
        #expect(Self.found("%PDF-1.7 starts") == "PDF")
        #expect(Self.found("....ftypheic....") == "HEIF")
    }

    @Test func findsEachHeaderInBase64AtEveryAlignment() {
        for (format, header) in Self.headers {
            let file = Data(header + Self.noise(60, seed: 7))
            let standard = file.base64EncodedString()
            let url = standard.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            for encoded in [standard, url] {
                for junk in ["", "Q", "Qx", "Qx9"] {
                    #expect(Self.found("payload " + junk + encoded + " end") == format, "\(format) after \(junk)")
                }
            }
            let middle = Data(Self.noise(3000, seed: 11) + header + Self.noise(7000, seed: 13)).base64EncodedString()
            #expect(Self.found(middle) == format, "\(format) in a 10 KiB run")
        }
    }

    @Test func leavesARunShorterThan64Characters() {
        let encoded = Data(Self.headers[0].1 + Array(repeating: 0x41, count: 31)).base64EncodedString()
        let run = encoded.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        #expect(run.count == 63)
        #expect(Self.found(run) == nil)
        #expect(Self.found(run + "A") != nil)
    }

    @Test func findsNothingInOrdinaryText() throws {
        #expect(Self.found(Data(Self.noise(10 << 10, seed: 42)).base64EncodedString()) == nil, "random base64")
        #expect(Self.found("BM is a prefix, icns a word, and both are text") == nil)
        let capture = try DiagnosticsFixtures.text("log-show.ndjson")
        #expect(capture.split(separator: "\n").allSatisfy { ImageMarkers.finding(inLine: $0) == nil })
        let crash = try DiagnosticsFixtures.text("user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        #expect(crash.split(separator: "\n").allSatisfy { ImageMarkers.finding(inLine: $0) == nil })
        let wevtutil = """
            Event[0]:
              Log Name: System
              Source: User32
              Date: 2026-10-28T07:06:08.2000000Z
              Event ID: 1074
              Task: N/A
              Level: Information
              Computer: WINDEV
              Description:
            The process C:\\Program Files\\OSMates\\osmates-agent.exe (WINDEV) has initiated the power off of computer \
            WINDEV on behalf of user NT AUTHORITY\\SYSTEM for the following reason: Other (Planned)
             Reason Code: 0x80000000
             Shutdown Type: power off
            """
        #expect(wevtutil.split(separator: "\n").allSatisfy { ImageMarkers.finding(inLine: $0) == nil })
    }

    @Test func cleansLinesAndStrings() {
        let png = Data(Self.headers[0].1 + Self.noise(60, seed: 3)).base64EncodedString()
        let (text, replaced) = ImageMarkers.cleaned(lines: "one\n\(png)\nthree")
        #expect(text == "one\n[line left out: looked like PNG]\nthree" && replaced == ["PNG": 1])
        var counted: [String: Int] = [:]
        #expect(ImageMarkers.cleaned(string: "plain", counting: &counted) == "plain")
        #expect(ImageMarkers.cleaned(string: png, counting: &counted) == "[left out: looked like PNG]")
        #expect(counted == ["PNG": 1])
        #expect(ImageMarkers.finding(inBytes: Self.headers[1].1) == "JPEG")
    }

    // `base64` wraps at 76 characters: only the first line holds the header, and every line goes.
    @Test func cleansWrappedBase64Whole() {
        let png = Data(Self.headers[0].1 + Self.noise(400, seed: 5)).base64EncodedString(
            options: .lineLength76Characters
        )
        .replacingOccurrences(of: "\r\n", with: "\n")
        let lines = png.split(separator: "\n")
        #expect(lines.count == 8 && lines.dropFirst().allSatisfy { ImageMarkers.finding(inLine: $0) == nil })
        let (text, replaced) = ImageMarkers.cleaned(lines: "before\n\(png)\nafter")
        #expect(text.split(separator: "\n").count == lines.count + 2)
        #expect(
            text.split(separator: "\n").dropFirst().dropLast().allSatisfy { $0 == "[line left out: looked like PNG]" })
        #expect(text.hasPrefix("before\n") && text.hasSuffix("\nafter") && replaced == ["PNG": 1])

        let indented = png.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n")
        let (prefixed, _) = ImageMarkers.cleaned(lines: "icon: " + indented.dropFirst(4))
        #expect(prefixed.split(separator: "\n").allSatisfy { $0 == "[line left out: looked like PNG]" }, "\(prefixed)")
        var counted: [String: Int] = [:]
        #expect(ImageMarkers.cleaned(string: png, counting: &counted) == "[left out: looked like PNG]")

        // The body alone, after its first line went, is still an image's.
        let body = Data(Self.noise(400, seed: 6)).base64EncodedString(options: .lineLength76Characters)
            .replacingOccurrences(of: "\r\n", with: "\n")
        #expect(ImageMarkers.cleaned(lines: "x\n" + body).replaced.isEmpty, "noise without a header stays")
    }
}

enum DiagnosticsFixtures {
    static func url(_ path: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/Diagnostics/" + path, withExtension: nil), "\(path)")
    }

    static func text(_ path: String) throws -> String {
        try String(contentsOf: url(path), encoding: .utf8)
    }
}
