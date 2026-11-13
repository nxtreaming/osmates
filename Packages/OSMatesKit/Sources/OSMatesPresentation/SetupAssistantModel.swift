import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The creator's setup assistant: the person's words, a draft from the model on this Mac, checked against the catalog
// and this Mac, and the creator's form filled with it. It creates nothing: the form's Create does. It shows only while
// the model is available (ADR-0201).
@MainActor
@Observable
public final class SetupAssistantModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case drafting
        case failed(SetupAssistantFailure)
    }

    public var words = ""
    public private(set) var availability: SetupAssistantAvailability
    public private(set) var phase = Phase.idle

    @ObservationIgnored private let drafter: any MachineDrafter
    @ObservationIgnored private let entitlement: @MainActor () -> Entitlement?
    @ObservationIgnored private var drafting: Task<Void, Never>?

    // `entitlement` is the edition osmatesd last said, nil before it answers.
    public init(drafter: any MachineDrafter, entitlement: @escaping @MainActor () -> Entitlement?) {
        self.drafter = drafter
        self.entitlement = entitlement
        availability = drafter.availability
    }

    public var isShown: Bool { availability.isAvailable }

    public var isDrafting: Bool { phase == .drafting }

    public var failure: SetupAssistantFailure? {
        if case .failed(let failure) = phase { failure } else { nil }
    }

    private var trimmedWords: String {
        words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isTooLong: Bool { trimmedWords.count > MachineDraft.maximumWordsLength }

    public var canDraft: Bool {
        isShown && !isDrafting && !trimmedWords.isEmpty && !isTooLong
    }

    // Asked each time the creator's first step shows. A draft under way when the model goes stays until it ends.
    public func refresh() {
        availability = drafter.availability
    }

    // The draft runs while the person may change their mind: Stop cancels it, and a cancelled draft fills nothing.
    @discardableResult
    public func start(into creator: MachineCreatorModel) -> Task<Void, Never>? {
        guard canDraft, !creator.isCreating else { return nil }
        let words = trimmedWords
        let facts = creator.draftFacts(entitlement: entitlement())
        phase = .drafting
        let task = Task { [drafter] in
            let result: Result<MachineDraft, SetupAssistantFailure>
            do throws(SetupAssistantFailure) {
                result = .success(try await drafter.draft(from: words, facts: facts))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            finish(result, facts: facts, into: creator)
        }
        drafting = task
        return task
    }

    public func stop() {
        drafting?.cancel()
        drafting = nil
        if isDrafting {
            phase = .idle
        }
    }

    private func finish(
        _ result: Result<MachineDraft, SetupAssistantFailure>, facts: MachineDraftFacts,
        into creator: MachineCreatorModel
    ) {
        drafting = nil
        do {
            let draft = try result.get()
            let fitted = try draft.fitted(to: facts.templates, host: facts.host)
            guard !creator.isCreating else {
                phase = .idle
                return
            }
            creator.apply(fitted)
            phase = .idle
        } catch let failure as SetupAssistantFailure {
            phase = .failed(failure)
        } catch let refusal as MachineDraft.Refusal {
            phase = .failed(.refused(refusal))
        } catch {
            phase = .failed(.failed(String(describing: error)))
        }
    }
}
