import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Page 4: sign in for Pro, after the download started, with Sign In Later one click away. The rest of the account
// stays in Settings > Account (ADR-0236 point 10).
struct WelcomeAccountPage: View {
    let account: AccountStep
    let manageMacs: () -> Void

    private var model: AccountModel { account.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WelcomeHeader(title: WelcomeWords.accountTitle, lead: WelcomeWords.accountLead)
            switch account.state {
            case .asking, .signingIn:
                WelcomeBody(WelcomeWords.accountBody)
                Form {
                    LabeledContent {
                        Text(verbatim: WelcomeWords.runs(model.entitlement?.edition ?? .free))
                    } label: {
                        Text(verbatim: WelcomeWords.thisMac)
                    }
                }
                .formStyle(.columns)
                .padding(.top, 4)
                WelcomeFooter(WelcomeWords.accountFooter)
            case .signedIn:
                signedIn
                    .padding(.top, 8)
            case .failed:
                WelcomeProblem(
                    AccountWords.failure(.signIn), suggestion: model.failure.map { Explanation($0.error).description }
                )
                .accessibilityIdentifier("welcome.account.failure")
            }
        }
        .disabled(account.state == .signingIn)
        .animation(.smooth, value: account.state)
    }

    private var signedIn: some View {
        let entitlement = model.entitlement
        let edition = entitlement?.edition ?? .free
        return VStack(alignment: .leading, spacing: 8) {
            WelcomeReachedLabel(WelcomeWords.signedIn(as: model.status?.email))
                .accessibilityIdentifier("welcome.account.signedIn")
            WelcomeBody(WelcomeWords.thisMacRuns(edition))
            if let entitlement {
                if edition == .free {
                    WelcomeBody(EditionWords.standing(entitlement, signedIn: true))
                } else if let release = entitlement.updatesFromName {
                    WelcomeBody(WelcomeWords.updatesFrom(release))
                }
                if case .macLimit? = entitlement.lapse {
                    Button(WelcomeWords.manageMacs, action: manageMacs)
                        .controlSize(.large)
                        .padding(.top, 4)
                        .accessibilityIdentifier("welcome.account.manageMacs")
                }
            }
        }
    }
}
