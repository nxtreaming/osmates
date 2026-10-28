import Foundation
import OSMatesDomain
import Testing

// A guest program's output as asciicast v2: both streams as `o` events, each decoded on its own, line feeds as a
// terminal shows them, OSCs but titles and device control strings left out as a terminal parses both streams
// (ADR-0101 point 7).
@Suite struct AsciicastTests {
    static let start = Date(timeIntervalSince1970: 1_790_000_000.25)

    func writer(limit: UInt64 = 64 << 20) -> AsciicastWriter {
        AsciicastWriter(start: Self.start, title: "/bin/sh", limit: limit)
    }

    // The event's code and text, from its JSON line.
    func event(_ data: Data?) throws -> (seconds: Double, code: String, text: String) {
        let line = try #require(data)
        #expect(line.last == 0x0A)
        let array = try #require(try JSONSerialization.jsonObject(with: line) as? [Any])
        return (
            try #require(array[0] as? Double), try #require(array[1] as? String), try #require(array[2] as? String)
        )
    }

    func text(_ data: Data?) throws -> String {
        try event(data).text
    }

    @Test func writesAV2Header() {
        var writer = writer()
        let header = writer.header()
        #expect(
            String(decoding: header, as: UTF8.self)
                == #"{"height":24,"timestamp":1790000000,"title":"/bin/sh","version":2,"width":80}"# + "\n")
        #expect(writer.kept == UInt64(header.count))
    }

    @Test func writesOutputAsOEventsWithSecondsSinceTheStart() throws {
        var writer = writer()
        let data = writer.output(Data("hi".utf8), from: .standardOutput, at: 1.5)
        #expect(data == Data((#"[1.5,"o","hi"]"# + "\n").utf8))
        let later = try event(writer.output(Data("x".utf8), from: .standardError, at: 2.0000004))
        #expect(later.seconds == 2 && later.code == "o" && later.text == "x")
        #expect(writer.seen == 3)
    }

    @Test func carriesAUTF8SequenceSplitAcrossChunks() throws {
        var writer = writer()
        #expect(writer.output(Data([0xC3]), from: .standardOutput, at: 0) == nil)
        #expect(try text(writer.output(Data([0xA9]), from: .standardOutput, at: 0)) == "é")
    }

    @Test func keepsASplitSequenceWhenTheOtherStreamComesBetween() throws {
        var writer = writer()
        #expect(writer.output(Data([0xC3]), from: .standardOutput, at: 0) == nil)
        #expect(try text(writer.output(Data("x".utf8), from: .standardError, at: 0)) == "x")
        #expect(try text(writer.output(Data([0xA9]), from: .standardOutput, at: 0)) == "é")
    }

    @Test func replacesInvalidBytes() throws {
        var writer = writer()
        #expect(try text(writer.output(Data([0x61, 0xFF, 0x62]), from: .standardOutput, at: 0)) == "a\u{FFFD}b")
        // A sequence the stream never finishes is one U+FFFD at the end.
        #expect(writer.output(Data([0xE2, 0x82]), from: .standardError, at: 0) == nil)
        let end = String(decoding: writer.end("exit 0", at: 1), as: UTF8.self)
        #expect(end.contains("\u{FFFD}") && end.hasSuffix(#"[1,"m","exit 0"]"# + "\n"))
    }

    @Test func writesLineFeedsAsCarriageReturnLineFeeds() throws {
        var writer = writer()
        #expect(try text(writer.output(Data("a\nb".utf8), from: .standardOutput, at: 0)) == "a\r\nb")
        #expect(try text(writer.output(Data("c\r\n".utf8), from: .standardOutput, at: 0)) == "c\r\n")
        // A CR at a chunk's end and the LF that follows are one pair, in their own stream only.
        #expect(try text(writer.output(Data("d\r".utf8), from: .standardOutput, at: 0)) == "d\r")
        #expect(try text(writer.output(Data("\n".utf8), from: .standardError, at: 0)) == "\r\n")
        #expect(try text(writer.output(Data("\ne".utf8), from: .standardOutput, at: 0)) == "\ne")
    }

    @Test func escapesControlCharacters() {
        var writer = writer()
        let data = writer.output(Data("\u{1B}[31mred\u{1B}[0m\u{7}".utf8), from: .standardOutput, at: 0)
        #expect(data == Data((#"[0,"o","\u001b[31mred\u001b[0m\u0007"]"# + "\n").utf8))
    }

    @Test func removesClipboardWritesAndDeviceControlStrings() throws {
        var writer = writer()
        func shown(_ text: String, _ stream: GuestOutputStream = .standardOutput) -> String {
            writer.output(Data(text.utf8), from: stream, at: 0).flatMap { try? self.text($0) } ?? ""
        }
        // OSC 52 ended by BEL, and by ST split across chunks.
        #expect(shown("a\u{1B}]52;c;aGk=\u{7}b") == "ab")
        #expect(shown("c\u{1B}]5") == "c")
        #expect(shown("2;c;aGk=\u{1B}") == "")
        #expect(shown("\\d") == "d")
        // DCS, APC, PM and SOS in their ESC and C1 forms; C1's ST ends them too.
        #expect(shown("e\u{1B}Pq#0;2;0;0;0\u{1B}\\f") == "ef")
        #expect(shown("g\u{1B}_secret\u{1B}\\h\u{1B}^pm\u{1B}\\i\u{1B}Xsos\u{1B}\\j") == "ghij")
        #expect(shown("k\u{90}dcs\u{9C}l\u{9F}apc\u{9C}m\u{9E}pm\u{9C}n\u{98}sos\u{9C}o") == "klmno")
        // A title and colors stay.
        #expect(shown("\u{1B}]0;title\u{7}\u{1B}[32mgreen") == "\u{1B}]0;title\u{7}\u{1B}[32mgreen")
        #expect(shown("\u{9D}52;c;eA==\u{9C}p") == "p")
        #expect(writer.removed == 11)
        let end = try text(writer.end("exit 0", at: 1))
        #expect(end == "exit 0, 11 control strings left out")
    }

    // A terminal reads both streams as one: an ESC on stdout and the rest of an OSC 52 on stderr are one string.
    @Test func filtersBothStreamsAsOne() throws {
        var writer = writer()
        let first = writer.output(Data("\u{1B}\u{1B}".utf8), from: .standardOutput, at: 0)
        let second = writer.output(Data("]52;c;aGk=\u{7}".utf8), from: .standardError, at: 0)
        let shown = try [first, second].compactMap(\.self).map(text).joined()
        #expect(!shown.contains("]52;") && writer.removed == 1, "\(shown.debugDescription)")
    }

    // As a VT parser takes them: a second ESC starts again, a C0 control acts inside an escape and is skipped in an
    // OSC's number, which is an integer of any length; an OSC that is not a title is left out.
    @Test(arguments: [
        "\u{1B}\u{1B}]52;c;aGk=\u{7}", "\u{1B}\u{1B}Paq\u{1B}\\", "\u{1B}\u{1B}XaGk=\u{1B}\\",
        "\u{1B}\u{1B}^aGk=\u{1B}\\",
        "\u{1B}\u{1B}_aGk=\u{1B}\\", "\u{1B}\u{0}]52;c;aGk=\u{7}", "\u{1B}]5\u{0}2;c;aGk=\u{7}",
        "\u{1B}]052;c;aGk=\u{7}",
        "\u{1B}\u{0}PaGk=\u{1B}\\", "\u{1B}]5522;type=write;aGk=\u{7}", "\u{1B}]1337;Copy=:aGk=\u{7}",
        "\u{1B}]123456789012345678901234567890;aGk=\u{7}", "\u{1B}]8;;https://aGk=\u{1B}\\",
    ])
    func leavesOutWhatATerminalTakesAsAString(_ input: String) throws {
        var writer = writer()
        let shown = try text(writer.output(Data((input + "x").utf8), from: .standardOutput, at: 0))
        #expect(
            !shown.contains("\u{1B}") && !shown.contains("aGk") && shown.hasSuffix("x"), "\(shown.debugDescription)")
        #expect(writer.removed == 1)
    }

    // Terminals differ on what follows ESC beyond ASCII; without the ESC the rest is text.
    @Test func dropsAnESCBeforeACharacterBeyondASCII() throws {
        var writer = writer()
        let shown = try text(writer.output(Data("\u{1B}é]52;c;aGk=\u{7}".utf8), from: .standardOutput, at: 0))
        #expect(shown == "é]52;c;aGk=\u{7}" && writer.removed == 0)
    }

    @Test func keepsATitleByItsNumbersValue() throws {
        var writer = writer()
        #expect(
            try text(writer.output(Data("\u{1B}]002;t\u{7}".utf8), from: .standardOutput, at: 0)) == "\u{1B}]2;t\u{7}")
        #expect(try text(writer.output(Data("\u{1B}\u{7}[1m".utf8), from: .standardOutput, at: 0)) == "\u{7}\u{1B}[1m")
    }

    // Written, it would join what the terminal reads after the cast.
    @Test func writesNoUnfinishedESCOrOSCAtTheEnd() throws {
        var writer = writer()
        #expect(writer.output(Data("\u{1B}]5".utf8), from: .standardOutput, at: 0) == nil)
        #expect(try text(writer.end("exit 0", at: 1)) == "exit 0, 1 control strings left out")
        var other = self.writer()
        #expect(try text(other.output(Data("a\u{1B}".utf8), from: .standardError, at: 0)) == "a")
        #expect(try text(other.end("exit 0", at: 1)) == "exit 0")
    }

    @Test func cutsAt64MiBWithAMarker() throws {
        var writer = writer(limit: 200)
        var cut: (seconds: Double, code: String, text: String)?
        for index in 0..<20 {
            guard let data = writer.output(Data(String(repeating: "x", count: 20).utf8), from: .standardOutput, at: 1)
            else { continue }
            let event = try event(data)
            if event.code == "m" {
                #expect(cut == nil, "one marker, at \(index)")
                cut = event
            }
        }
        #expect(cut?.text == "output cut" && writer.isCut)
        // Six events of 31 bytes fit in 200; the marker follows them.
        #expect(writer.seen == 400 && writer.kept == 6 * 31 + 21)
        #expect(writer.output(Data("y".utf8), from: .standardError, at: 2) == nil)
        #expect(try text(writer.end("exit 0", at: 3)) == "exit 0")
        #expect(RecordingLimits().cast == 64 << 20)
    }

    @Test(arguments: ["exit 3", "signal 9", "timed out", "cancelled", "recording closed"])
    func endsWithAMarker(_ end: String) throws {
        var writer = writer()
        _ = writer.header()
        _ = writer.output(Data("x".utf8), from: .standardOutput, at: 0.5)
        let marker = try event(writer.end(end, at: 2.25))
        #expect(marker.code == "m" && marker.text == end && marker.seconds == 2.25)
    }

    // The digest is of every byte the writer gave, which the cast file holds.
    @Test func digestsWhatItWrote() {
        var writer = writer()
        var file = writer.header()
        file += writer.output(Data("one\n".utf8), from: .standardOutput, at: 0) ?? Data()
        file += writer.end("exit 0", at: 1)
        #expect(writer.sha256 == AuditDigest.sha256Hex(file) && writer.kept == UInt64(file.count))
    }
}
