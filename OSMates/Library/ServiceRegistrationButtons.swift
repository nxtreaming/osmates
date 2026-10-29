import OSMatesPresentation
import SwiftUI

// While osmatesd does not run: the problem's actions, and Try Again for macOS's own failure, or Register. The same in
// the welcome, the library and Settings (ADR-0104, ADR-0106).
struct ServiceRegistrationButtons: View {
    @Environment(ServiceRegistration.self) private var registration

    var body: some View {
        if let problem = registration.problem {
            ForEach(problem.explanation.actions, id: \.self) { action in
                Button(RecoveryText.title(of: action)) { registration.perform(action) }
                    .accessibilityIdentifier(RecoveryText.identifier(of: action))
            }
            if registration.offersTryAgain {
                Button("Try Again") { Task { await registration.register() } }
                    .disabled(registration.isRegistering)
            }
        } else if !registration.isEnabled {
            Button("Register") { Task { await registration.register() } }
                .disabled(registration.isRegistering)
                .accessibilityIdentifier("library.register")
        }
    }
}
