import Foundation
import Testing

@testable import OSMatesDomain

// A cast as the Output pane shows it: plain lines as a terminal leaves them, nothing a terminal acts on (ADR-0107
// point 12).
@Suite struct AsciicastTextTests {
    static let header = #"{"height":24,"timestamp":1,"title":"sh","version":2,"width":80}"#

    static func cast(_ events: [(String, String)]) -> Data {
        var text = header + "\n"
        for (index, (code, output)) in events.enumerated() {
            let encoded = (try? JSONEncoder().encode(output)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
            text += "[\(Double(index) / 10),\"\(code)\",\(encoded)]\n"
        }
        return Data(text.utf8)
    }

    static func bytes(of line: AsciicastText.Line) -> Int {
        switch line {
        case .text(let words): words.utf8.count
        case .marker: 0
        }
    }

    static func text(_ output: String...) throws -> [AsciicastText.Line] {
        try AsciicastText.render(cast(output.map { ("o", $0) }), isCut: false).lines
    }

    @Test func keepsPlainOutput() throws {
        #expect(try Self.text("hello\r\n", "world\r\n") == [.text("hello"), .text("world")])
        #expect(try Self.text("no line end") == [.text("no line end")])
    }

    @Test func dropsColorsAndCursorMoves() throws {
        #expect(
            try Self.text("\u{1B}[1;31mred\u{1B}[0m \u{1B}[2J\u{1B}[10;5Hmoved\u{1B}[K\r\n") == [.text("red moved")])
        #expect(try Self.text("\u{1B}(Bcharset \u{1B}7saved\u{1B}8\r\n") == [.text("charset saved")])
    }

    @Test func aCarriageReturnOverwrites() throws {
        #expect(try Self.text("progress 10%\rprogress 100%\r\n") == [.text("progress 100%")])
        #expect(try Self.text("abcdef\rXY\r\n") == [.text("XYcdef")])
    }

    @Test func crlfIsOneLineEnd() throws {
        #expect(try Self.text("a\r\nb\r\n\r\nc") == [.text("a"), .text("b"), .text(""), .text("c")])
    }

    @Test func backspaceAndTab() throws {
        #expect(try Self.text("ab\u{8}c\r\n") == [.text("ac")])
        #expect(try Self.text("a\tb\r\n") == [.text("a       b")])
        #expect(try Self.text("\u{8}\u{8}x\r\n") == [.text("x")])
    }

    @Test func dropsOSCInBothForms() throws {
        #expect(
            try Self.text("a\u{1B}]52;c;aGk=\u{7}b\u{9D}52;c;aGk=\u{9C}c\u{1B}]0;title\u{1B}\\d\r\n") == [.text("abcd")]
        )
    }

    @Test func dropsDCSAPCPMSOS() throws {
        let output =
            "\u{1B}Pq#0\u{1B}\\a\u{1B}_apc\u{1B}\\b\u{1B}^pm\u{1B}\\c\u{1B}Xsos\u{1B}\\d\u{90}x\u{9C}\u{9F}y\u{9C}e\r\n"
        #expect(try Self.text(output) == [.text("abcde")])
    }

    @Test func dropsC1CSI() throws {
        #expect(try Self.text("\u{9B}31mred\u{9B}0m\u{85}\r\n") == [.text("red")])
    }

    @Test func escapesBidiControls() throws {
        #expect(try Self.text("abc\u{202E}fed\u{2066}x\r\n") == [.text("abc\\u{202e}fed\\u{2066}x")])
    }

    @Test func markersAreLinesOfTheirOwn() throws {
        let lines = try AsciicastText.render(
            Self.cast([("o", "out"), ("m", "exit 0"), ("o", "more\r\n")]), isCut: false
        )
        .lines
        #expect(lines == [.text("out"), .marker("exit 0"), .text("more")])
    }

    @Test func cutsAt8MiBAnd64KiBALine() throws {
        let long = try AsciicastText.render(
            Self.cast([("o", String(repeating: "x", count: 100) + "\r\n")]), isCut: false, limit: 1000, lineLimit: 10)
        #expect(long.lines == [.text("xxxxxxxxxx…")] && !long.isCut)
        let many = try AsciicastText.render(
            Self.cast((0..<50).map { _ in ("o", "line of text\r\n") }), isCut: false, limit: 100, lineLimit: 64)
        #expect(many.isCut && many.lines.count < 50)
        #expect(many.lines.reduce(0) { $0 + Self.bytes(of: $1) } <= 100)
    }

    @Test func dropsALastLineTheReaderCut() throws {
        var data = Self.cast([("o", "kept\r\n"), ("o", "cut off\r\n")])
        data.removeLast(5)
        let cut = try AsciicastText.render(data, isCut: true)
        #expect(cut.lines == [.text("kept")] && cut.isCut && cut.unreadable == 0)
        let whole = try AsciicastText.render(data, isCut: false)
        #expect(whole.unreadable == 1)
    }

    @Test func countsLinesItCannotRead() throws {
        let data = Data((Self.header + "\nnot json\n[1,\"o\"]\n[0.1,\"o\",\"ok\\r\\n\"]\n").utf8)
        let text = try AsciicastText.render(data, isCut: false)
        #expect(text.unreadable == 2 && text.lines == [.text("ok")])
    }

    @Test func needsAVersion2Header() throws {
        #expect(throws: AsciicastTextError.notAVersion2Cast) {
            try AsciicastText.render(Data((#"{"version":1}"# + "\n[0.1,\"o\",\"x\"]\n").utf8), isCut: false)
        }
        #expect(throws: AsciicastTextError.notAVersion2Cast) { try AsciicastText.render(Data(), isCut: false) }
    }
}
