import Foundation
import OSMatesDomain

// A language model on this Mac that drafts a new machine from the person's words, with tools that answer from
// `facts`. It reaches no network and creates nothing: the creator's form takes the draft (ADR-0201).
public protocol MachineDrafter: Sendable {
    // Read again each time the creator shows: the model may have finished downloading, or been turned off.
    var availability: SetupAssistantAvailability { get }

    func draft(from words: String, facts: MachineDraftFacts) async throws(SetupAssistantFailure) -> MachineDraft
}
