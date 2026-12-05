import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The welcome's background service page over ServiceRegistration. Continue registers, so macOS's notice comes right
// after the page that predicts it (ADR-0236).
@MainActor
@Observable
public final class ServiceStep {
    public enum State: Hashable, Sendable {
        case asking
        case working
        case waitingForApproval
        case missingFromApp
        case failed(Explanation)
        case done
    }

    public let registration: ServiceRegistration

    init(registration: ServiceRegistration) {
        self.registration = registration
    }

    public var state: State {
        if registration.isRegistering { return .working }
        if registration.isEnabled { return .done }
        switch registration.problem {
        case .waitingForApproval?: return .waitingForApproval
        case .missingFromApp?: return .missingFromApp
        case let problem?: return .failed(problem.explanation)
        case nil: return .asking
        }
    }

    public var isDone: Bool { state == .done }

    func register() async {
        await registration.register()
    }

    func checkApproval() async {
        await registration.checkApproval()
    }

    func openLoginItems() {
        registration.perform(.openLoginItems)
    }
}
