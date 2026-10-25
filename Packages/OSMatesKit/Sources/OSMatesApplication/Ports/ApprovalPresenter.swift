import Foundation
import OSMatesDomain

// Makes sure the person can see a question for them (ADR-0077 point 7).
public protocol ApprovalPresenter: Sendable {
    // Opens the app without bringing it forward, when no app waits for questions.
    func openApp() async
}
