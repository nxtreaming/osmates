import Foundation
import Testing

@testable import OSMatesDomain

// The request both clients make; the same one gives the same archive (ADR-0100 point 1).
@Suite struct DiagnosticsRequestTests {
    static let date = Date(timeIntervalSince1970: 1_793_170_992.25)

    @Test func holdsTheWindowTo1HourThrough7Days() throws {
        for window in [Duration.seconds(3599), .seconds(7 * 24 * 3600 + 1)] {
            #expect(throws: DiagnosticsRequestError.self) {
                try DiagnosticsRequest(machine: nil, window: window, date: Self.date, timeZone: .gmt)
            }
        }
        for window in DiagnosticsRequest.windows {
            #expect(throws: Never.self) {
                try DiagnosticsRequest(machine: nil, window: window, date: Self.date, timeZone: .gmt)
            }
        }
    }

    @Test func dropsTheGuestWithoutAMachine() throws {
        #expect(try !DiagnosticsRequest(machine: nil, date: Self.date, timeZone: .gmt).parts.contains(.guest))
        #expect(try DiagnosticsRequest(machine: "dev", date: Self.date, timeZone: .gmt).parts.contains(.guest))
        #expect(try !DiagnosticsRequest(machine: "dev", date: Self.date, timeZone: .gmt).parts.contains(.audit))
    }

    @Test func encodesItsPartsSortedWhateverTheSetsOrder() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let request = try DiagnosticsRequest(
            machine: "dev", parts: Set(DiagnosticsPart.allCases.reversed()), date: Self.date, timeZone: .gmt)
        let first = try encoder.encode(request)
        let decoded = try JSONDecoder().decode(DiagnosticsRequest.self, from: first)
        let again = try encoder.encode(decoded)
        #expect(decoded == request && again == first)
        #expect(
            String(decoding: first, as: UTF8.self).contains(
                #""parts":["logs","reports","panics","machines","guest","audit"]"#))
    }

    @Test func namesTheArchiveInTheRequestsZone() throws {
        let saigon = try #require(TimeZone(identifier: "Asia/Ho_Chi_Minh"))
        let local = try DiagnosticsRequest(machine: nil, date: Self.date, timeZone: saigon)
        let utc = try DiagnosticsRequest(machine: nil, date: Self.date, timeZone: .gmt)
        #expect(local.folderName == "OSMates-Diagnostics-2026-10-28-140312")
        #expect(utc.folderName == "OSMates-Diagnostics-2026-10-28-070312")
        #expect(local.fileName == "OSMates-Diagnostics-2026-10-28-140312.zip")
    }
}
