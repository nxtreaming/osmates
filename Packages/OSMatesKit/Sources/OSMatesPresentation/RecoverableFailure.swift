import Foundation
import OSMatesApplication
import OSMatesDomain

// A failure as an alert shows it (ADR-0104): its title says what failed, its recovery suggestion is the explanation,
// and its actions are those the window that shows it performs. OK comes first and is the default; no action is.
public struct RecoverableFailure: LocalizedError, Identifiable, Sendable {
    public let id = UUID()
    public var title: String
    public var explanation: Explanation
    public var actions: [RecoveryAction]

    public init(title: String, error: any Error, performing kinds: Set<RecoveryAction.Kind>) {
        self.title = title
        explanation = Explanation(error)
        actions = explanation.actions.filter { kinds.contains($0.kind) }
    }

    public var errorDescription: String? { title }
    public var recoverySuggestion: String? { explanation.description }
}
