import Foundation
import OSMatesDomain

// An action on a guest's element and whether its effect shows (ADR-0058).
public struct ElementActionOutcome: Codable, Hashable, Sendable {
    public var result: ElementActionResult
    public var verification: Verification

    public init(result: ElementActionResult, verification: Verification) {
        self.result = result
        self.verification = verification
    }

    // Verified when the element shows the effect, or, for an action nothing can compare, when the screen changed
    // within a second; `screenChanged` is nil when it was not looked at.
    init(_ result: ElementActionResult, of action: ElementAction, screenChanged: Bool?) {
        let ran = "\(result.pattern.rawValue) ran on \(action.ref)"
        let verification: Verification
        if !result.isAnswered {
            verification = Verification(
                .unverified,
                "\(result.pattern.rawValue) on \(action.ref) did not answer in time; the action may have happened. "
                    + "Read the elements or the screen again.")
        } else {
            switch result.effect {
            case .changed:
                verification = Verification(.verified, "\(ran), and the element changed.")
            case .gone:
                verification = Verification(
                    .verified, "\(ran), and the element is gone, as a closed dialog's button is.")
            case .unchanged:
                verification = Verification(.unverified, "\(ran), and the element shows no change.")
            case .unknown where screenChanged == true:
                verification = Verification(.verified, "\(ran), and the screen changed within a second.")
            case .unknown:
                verification = Verification(
                    .unverified, "\(ran); neither the element nor the screen showed a change within a second.")
            }
        }
        self.init(result: result, verification: verification)
    }
}

extension VirtualMachineService {
    public func actAndVerify(_ action: ElementAction, in id: VirtualMachineID) async throws -> ElementActionOutcome {
        let before = try await displayState(of: id).frame
        let result = try await act(action, in: id)
        var screenChanged: Bool?
        if result.effect == .unknown, result.isAnswered {
            let wait = try? await waitForDisplay(of: id, until: .changed(since: before), timeout: .seconds(1))
            screenChanged = wait?.isSatisfied ?? false
        }
        return ElementActionOutcome(result, of: action, screenChanged: screenChanged)
    }
}
