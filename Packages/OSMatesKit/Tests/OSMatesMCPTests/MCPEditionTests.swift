import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0164, ADR-0238: a session's tools and instructions are the same in every edition, and a refusal asks the person
// to look at the account or the plans.
@Suite(.timeLimit(.minutes(1))) struct MCPEditionTests {
    @Test func aRefusalAsksThePersonForTheAccountOrThePlans() throws {
        #expect(MCPRecovery.sentence(for: .accountSettings) == "Ask the person to look at OSMates Settings > Account.")
        #expect(
            MCPRecovery.sentence(for: .openPage(.plans))
                == "Ask the person to see what OSMates Pro and Team add: https://osmates.com/pricing.")
        let refusal = MCPRecovery.ErrorObject(ServiceError.editionRequired(.testMatrix, .free(.account)).explanation)
        #expect(refusal.kind == .failed && refusal.code == "editionRequired")
    }
}
