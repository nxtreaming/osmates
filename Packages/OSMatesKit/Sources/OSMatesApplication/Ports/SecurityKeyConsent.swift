import Foundation
import OSMatesDomain

// The person's answer on the Mac to the machine's security key, which only they give: Touch ID or the Mac's password
// after the question names the machine and the site (ADR-0199). Cancelling the task takes the question away.
public protocol SecurityKeyConsent: Sendable {
    func ask(_ question: SecurityKeyQuestion) async -> SecurityKeyAnswer
}
