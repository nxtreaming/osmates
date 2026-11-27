import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Signing out frees no place by itself; removing this Mac is off while its file holds it (ADR-0164 point 18).
struct AccountSignOutSheet: View {
    static let minimumWidth: CGFloat = 380
    static let idealWidth: CGFloat = 440

    @Environment(AccountModel.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var removesThisMac = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text(
                        verbatim: AccountWords.signOut(
                            email: account.status?.email, heldUntil: account.thisMacOfflineUntil)
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.account.signOut.summary")
                    Toggle(isOn: $removesThisMac) {
                        Text("Also remove this Mac from the account", bundle: .module)
                        Text(
                            verbatim: AccountWords.alsoRemove(account.status, heldUntil: account.thisMacOfflineUntil)
                        )
                        .foregroundStyle(.primary)
                    }
                    .disabled(!account.canRemoveThisMacOnSignOut)
                    .accessibilityIdentifier("settings.account.signOut.removeThisMac")
                } header: {
                    Text("Sign Out", bundle: .module)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if account.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Signing Out", bundle: .module))
                }
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("settings.account.signOut.cancel")
                // Not the default: it ends what the account gives this Mac.
                Button {
                    Task { await signOut() }
                } label: {
                    Text("Sign Out", bundle: .module)
                }
                .disabled(account.isBusy)
                .accessibilityIdentifier("settings.account.signOut.confirm")
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        .accountFailure(account)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.account.signOutSheet")
    }

    private func signOut() async {
        await account.signOut(removingThisMac: removesThisMac && account.canRemoveThisMacOnSignOut)
        if !account.isSignedIn {
            dismiss()
        }
    }
}
