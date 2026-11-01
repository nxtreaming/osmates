import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC
import Testing

// Only a session that could not be made is serviceUnreachable; a reply it cannot read stays its text (ADR-0130).
@Suite struct XPCTransportErrorTests {
    @Test func noSessionIsServiceUnreachable() {
        let explanation = Explanation(XPCTransportError.connectionFailed("Connection invalid"))
        #expect(explanation.code == "serviceUnreachable")
        #expect(explanation.suggestion == "Open OSMates if it is not open, then try again.")
    }

    // osmatesd may have taken the request before the reply was cut, as RetryRule has it.
    @Test func aCutReplyHasNoCodeAndSaysTheRequestMayHaveRun() {
        let explanation = Explanation(XPCTransportError.transportFailed("Connection interrupted"))
        #expect(explanation.code == nil)
        #expect(explanation.description.contains("may have been done"), "\(explanation)")
        #expect(!explanation.description.contains("cannot be reached"), "\(explanation)")
    }

    @Test func aReplyItCannotReadHasNoCode() {
        for error in [
            XPCTransportError.malformedMessage("x"), .unexpectedReply("y"), .rejected("z"),
        ] {
            #expect(Explanation(error).code == nil, "\(error)")
        }
    }
}
