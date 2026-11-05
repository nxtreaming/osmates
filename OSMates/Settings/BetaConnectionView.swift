import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Settings > Updates' and the welcome's connection to osmates.com (ADR-0154).
struct BetaConnectionView: View {
    let model: BetaModel
    // The surface's, such as `settings.updates.beta` or `welcome.beta`; each part adds its own name.
    let identifier: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                status
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier).status")
                if let note {
                    note
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("\(identifier).access")
                }
                if let failure = model.failure {
                    Label {
                        Self.text(of: failure)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier).failure")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var status: some View {
        switch model.status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking beta updates…")
            }
        case .notConnected:
            Text("Beta updates come to a Mac connected with your Discord account.")
        case .connected(let membership):
            Text("Beta updates: connected as \(membership.name)")
        case .ended, .unchecked:
            Text("Beta updates: connected")
        }
    }

    private var note: Text? {
        switch model.status {
        case .connected(let membership):
            switch membership.access {
            case .active: nil
            case .rules: Text("Accept the rules in the OSMates Discord server to get beta updates.")
            case .ended: Text("Your beta access ended.")
            case .unavailable: Text("Can't check your beta access right now.")
            }
        case .ended: Text("Your beta access ended.")
        case .unchecked: Text("Can't check your beta access right now.")
        case .checking, .notConnected: nil
        }
    }

    @ViewBuilder private var button: some View {
        if model.isBusy {
            ProgressView()
                .controlSize(.small)
        } else {
            switch model.status {
            case .notConnected:
                Button("Connect…") { Task { await model.connect() } }
                    .accessibilityIdentifier("\(identifier).connect")
            case .connected, .ended, .unchecked:
                Button("Disconnect") { Task { await model.disconnect() } }
                    .accessibilityIdentifier("\(identifier).disconnect")
            case .checking:
                EmptyView()
            }
        }
    }

    static func text(of failure: BetaLinkFailure) -> Text {
        switch failure {
        case .accessDenied:
            Text("This Discord account isn't a beta tester, or hasn't accepted the server's rules yet.")
        case .temporarilyUnavailable:
            Text("osmates.com can't reach Discord right now. Try again later.")
        case .expired:
            Text("The sign-in took too long. Try again.")
        case .slowDown:
            Text("Too many tries. Wait a minute, then try again.")
        case .stateMismatch, .unexpectedAnswer, .refused:
            Text("osmates.com's answer doesn't match this sign-in. Try again.")
        case .unreachable:
            Text("Can't reach osmates.com. Check your internet connection, then try again.")
        case .browser(let reason):
            Text("The browser couldn't sign in: \(reason)")
        case .keychain(let reason):
            Text("The keychain refused the connection: \(reason)")
        case .cancelled:
            Text(verbatim: "")
        }
    }
}
