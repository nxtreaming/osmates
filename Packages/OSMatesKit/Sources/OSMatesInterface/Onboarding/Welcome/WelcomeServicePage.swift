import OSMatesPresentation
import SwiftUI

// Page 2: what the background service is for, before Continue turns it on and macOS says so (ADR-0236 point 5).
// Waiting for approval, the bar's leading side says the page goes on by itself.
struct WelcomeServicePage: View {
    let service: ServiceStep

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch service.state {
            case .asking, .working:
                WelcomeHeader(title: WelcomeWords.serviceTitle, lead: BackgroundServiceWords.purpose)
                WelcomeBody(WelcomeWords.serviceBody)
            case .waitingForApproval:
                WelcomeHeader(
                    title: BackgroundServiceWords.title(.waitingForApproval),
                    lead: BackgroundServiceWords.description(.waitingForApproval))
            case .failed(let explanation):
                WelcomeHeader(title: WelcomeWords.serviceTitle, lead: BackgroundServiceWords.purpose)
                WelcomeProblem(
                    WelcomeWords.serviceFailed(explanation.problem.description), suggestion: explanation.suggestion
                )
                .accessibilityIdentifier("welcome.service.failure")
            case .missingFromApp:
                WelcomeHeader(title: WelcomeWords.serviceTitle, lead: BackgroundServiceWords.purpose)
                WelcomeProblem(WelcomeWords.serviceMissing, suggestion: WelcomeWords.downloadAgain)
            case .done:
                WelcomeHeader(title: WelcomeWords.serviceTitle, lead: BackgroundServiceWords.purpose)
                VStack(alignment: .leading, spacing: 12) {
                    WelcomeReachedLabel(BackgroundServiceWords.description(.running))
                        .accessibilityIdentifier("welcome.service.on")
                    WelcomeFooter(WelcomeWords.serviceOffFooter)
                }
            }
        }
    }
}
