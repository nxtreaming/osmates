import Foundation
import Testing

@testable import OSMatesDomain

// A console report kept a piece of the log at a time (ADR-0136).
struct ConsoleReadingTests {
    static func pieces(_ text: String, size: Int, from start: UInt64 = 0) -> [ConsolePiece] {
        let bytes = Array(text.utf8)
        return stride(from: 0, to: bytes.count, by: size).map { at in
            ConsolePiece(offset: start + UInt64(at), bytes: Data(bytes[at..<min(at + size, bytes.count)]))
        }
    }

    // Fedora Workstation's shutdown printed 20 KB after the line, more than the 16 KiB tail once read.
    @Test func aLineCountsHoweverMuchTheGuestPrintsAfterIt() {
        let shutdown = String(
            repeating: "[  OK  ] Stopped target \u{1B}[0;1;39mGraphical Interface\u{1B}[0m.\r\n", count: 4000)
        let log = "OSMATES-DESKTOP progress 100\r\n\nOSMATES-DESKTOP installed\n" + shutdown
        var reading = ConsoleReading<DesktopSetUpReport>()
        for piece in Self.pieces(log, size: 64 << 10) {
            reading.read(piece)
        }
        #expect(log.utf8.count > 200 << 10)
        #expect(reading.report == DesktopSetUpReport(progress: 100, installed: true))
        #expect(reading.offset == UInt64(log.utf8.count))
    }

    @Test func aLineSplitBetweenTwoReadsIsOneLine() {
        var reading = ConsoleReading<DesktopSetUpReport>()
        reading.read(ConsolePiece(offset: 0, bytes: Data("\nOSMATES-DESKTOP progress 4".utf8)))
        #expect(reading.report.progress == nil, "the line may go on")
        reading.read(ConsolePiece(offset: 27, bytes: Data("2\r\nOSMATES-DESKTOP inst".utf8)))
        #expect(reading.report.progress == 42)
        reading.read(ConsolePiece(offset: 50, bytes: Data("alled\r\n".utf8)))
        #expect(reading.report == DesktopSetUpReport(progress: 42, installed: true))
    }

    @Test func theLastLineWithoutABreakCountsAtTheEnd() {
        var reading = ConsoleReading<TemplateSealReport>()
        reading.read(ConsolePiece(offset: 0, bytes: Data("OSMATES-TEMPLATE sealed".utf8)))
        #expect(!reading.report.sealed)
        reading.end()
        #expect(reading.report.sealed)
        #expect(TemplateSealReport.read("OSMATES-TEMPLATE sealed") == TemplateSealReport(sealed: true))
    }

    // A guest that never ends its line holds a KiB of it, and the line's start still counts.
    @Test func aLongLineKeepsItsStart() {
        var reading = ConsoleReading<DesktopSetUpReport>()
        let long = "OSMATES-DESKTOP failed " + String(repeating: "x", count: 1 << 20)
        for piece in Self.pieces(long + "\n", size: 4096) {
            reading.read(piece)
        }
        #expect(reading.report.failure == String(repeating: "x", count: DesktopSetUpReport.failureLimit))
        var junk = ConsoleReading<DesktopSetUpReport>()
        for piece in Self.pieces(String(repeating: "y", count: 2048) + "OSMATES-DESKTOP installed\n", size: 512) {
            junk.read(piece)
        }
        #expect(junk.report == DesktopSetUpReport(), "a marker past a line's first KiB is no line of its own")
    }

    // A new run empties the log: what the old run said no longer counts.
    @Test func anEmptiedLogIsReadFromItsStart() {
        var reading = ConsoleReading<DesktopSetUpReport>()
        reading.read(ConsolePiece(offset: 0, bytes: Data("OSMATES-DESKTOP failed update: exit 100\nOSMATES-DESK".utf8)))
        #expect(reading.report.failure == "update: exit 100")
        reading.read(ConsolePiece(offset: 0, bytes: Data("OSMATES-DESKTOP progress 5\n".utf8)))
        #expect(reading.report == DesktopSetUpReport(progress: 5))
        #expect(reading.offset == 27)
    }

    @Test func linesEndAtCROrLFOnly() {
        #expect(DesktopSetUpReport.read("\rOSMATES-DESKTOP installed\r").installed)
        #expect(!DesktopSetUpReport.read("login: \u{0B}OSMATES-DESKTOP installed\n").installed)
    }
}
