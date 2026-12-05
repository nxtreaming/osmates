import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The welcome's sign-in for Pro over AccountModel, after the background service that holds the tokens. Free needs no
// account, so Sign In Later is one click (ADR-0236).
@MainActor
@Observable
public final class AccountStep {
    public enum State: Hashable, Sendable {
        case asking
        case signingIn
        // The model's failure says why; a closed page is no failure and asks again.
        case failed
        // The model's entitlement says Pro, or Free and why.
        case signedIn
    }

    public let model: AccountModel

    init(model: AccountModel) {
        self.model = model
    }

    public var state: State {
        if model.isSigningIn { return .signingIn }
        if model.isSignedIn { return .signedIn }
        if model.failure?.action == .signIn { return .failed }
        return .asking
    }

    // A build without the official app's account, or osmatesd not read yet, has nothing to ask.
    public var isInThisBuild: Bool {
        guard let status = model.status else { return false }
        return status.availability != .notInThisBuild
    }

    func signIn() async {
        model.failure = nil
        await model.signIn()
    }
}
