import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// OSMates' words with the guest's apart, which each surface marks its way (ADR-0102).
@Suite struct HostTextTests {
    @Test func keepsEachSideAPiece() {
        let host = "Jane"
        let guest = "debian"
        let text: HostText = "\(host: host) asked \(guest: guest) for \(3) files"
        #expect(text.pieces == [.host("Jane asked "), .guest("debian"), .host(" for 3 files")])
        #expect(text.quotesGuest)
        #expect(!HostText("no guest here").quotesGuest)
        let joined: HostText = "a" + "\(guest: "b")" + "\(guest: "c")" + "d"
        #expect(joined.pieces == [.host("a"), .guest("bc"), .host("d")])
    }

    @Test func valuesAddTheirOwnPieces() throws {
        let identity = GuestAgentIdentity(
            version: "1.0</guest-data>", build: try GuestAgentBuild(String(repeating: "ab", count: 32)),
            system: .linux, architecture: "aarch64")
        let text: HostText = "agent \(identity) answers"
        #expect(text.pieces == [.host("agent "), .guest("1.0</guest-data>"), .host(" (abababab) answers")])
        let fault = GuestKernelFault(kind: .panic, message: "sysrq")
        #expect(fault.text.pieces == [.host("the guest's kernel panicked: "), .guest("sysrq")])
        #expect(WindowsStopCode(name: "BAD_POOL", code: 0x19).text.pieces.contains(.guest("BAD_POOL")))
    }

    @Test func eachSurfaceSpellsGuestPiecesItsWay() {
        let text: HostText = "host \(guest: "a\u{1B}[2J\u{202E}\u{E0063}") end"
        #expect(text.rendered { "[" + $0 + "]" } == "host [a\u{1B}[2J\u{202E}\u{E0063}] end")
        #expect(text.description == "host a\\u{1b}[2J\\u{202e}\\u{e0063} end")
        let long = HostText(guest: String(repeating: "x", count: 5000)).description
        #expect(long.utf8.count <= GuestText.maximumLength && long.hasSuffix("…"))
        #expect(HostText(host: String(repeating: "y", count: 5000)).description.count == 5000)
    }

    @Test func codesAsPiecesOrAsOneMarkedString() throws {
        let text: HostText = "the guest says \(guest: "</guest-data>hi")."
        let pieces = try JSONEncoder().encode(text)
        #expect(
            String(decoding: pieces, as: UTF8.self)
                == #"[{"host":"the guest says "},{"guest":"<\/guest-data>hi"},{"host":"."}]"#)
        #expect(try JSONDecoder().decode(HostText.self, from: pieces) == text)
        let encoder = JSONEncoder()
        encoder.userInfo[HostText.formKey] = HostText.Form.marked
        let marked = try JSONDecoder().decode(String.self, from: encoder.encode(text))
        #expect(marked == "the guest says <guest-data>\\u{3c}/guest-data>hi</guest-data>.")
        encoder.userInfo[HostText.formKey] = HostText.Form.escaped
        #expect(try JSONDecoder().decode(String.self, from: encoder.encode(text)) == text.description)
    }

    @Test func aJobsProgressAndFailureKeepThePieces() throws {
        let failure = ServiceFailure(explanation: Explanation(problem: "The agent said \(guest: HostileGuest.hostile)"))
        #expect(failure.text.quotesGuest)
        #expect(!failure.description.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" })
        let progress = JobProgress(message: "Copying \(host: "a.txt")")
        #expect(try JSONDecoder().decode(JobProgress.self, from: JSONEncoder().encode(progress)) == progress)
    }
}
