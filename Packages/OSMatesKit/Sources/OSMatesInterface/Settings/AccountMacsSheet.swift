import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The account's Macs, this one first; removing this Mac signs it out, a Mac its file holds stays (ADR-0164 point 18).
struct AccountMacsSheet: View {
    static let minimumWidth: CGFloat = 400
    static let idealWidth: CGFloat = 480
    static let minimumHeight: CGFloat = 240

    @Environment(AccountModel.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var removing: AccountMac?

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            HStack {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings.account.macs.done")
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth, minHeight: Self.minimumHeight)
        .presentationSizing(.fitted)
        .onExitCommand { dismiss() }
        .task { await account.readMacs() }
        // Removing this Mac signs it out, which leaves no list to show.
        .onChange(of: account.isSignedIn) { _, isSignedIn in
            if !isSignedIn {
                dismiss()
            }
        }
        .confirmationDialog(
            Text(verbatim: removing.map(AccountWords.removeQuestion) ?? ""),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { mac in
            Button(role: .destructive) {
                Task { await account.remove(mac) }
            } label: {
                Text("Remove", bundle: .module)
            }
        } message: { mac in
            Text(verbatim: AccountWords.removeMessage(mac))
        }
        .accountFailure(account)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.account.macsSheet")
    }

    @ViewBuilder private var content: some View {
        if let macs = account.macs {
            Form {
                Section {
                    if macs.isEmpty {
                        Text("The account has no Mac yet.", bundle: .module)
                    }
                    ForEach(macs) { mac in
                        row(mac)
                    }
                } header: {
                    Text("The Account’s Macs", bundle: .module)
                } footer: {
                    Text(verbatim: AccountWords.macsFooter(limit: account.status?.macLimit))
                        .foregroundStyle(.primary)
                }
            }
            .formStyle(.grouped)
        } else if let problem = account.macsProblem {
            ContentUnavailableView {
                Label {
                    Text("Can’t Read the Account’s Macs", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text(verbatim: Explanation(problem).description)
            } actions: {
                Button {
                    Task { await account.readMacs() }
                } label: {
                    Text("Try Again", bundle: .module)
                }
                .accessibilityIdentifier("settings.account.macs.tryAgain")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("settings.account.macs.failure")
        } else {
            ProgressView()
                .accessibilityLabel(Text("Reading the Account’s Macs", bundle: .module))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ mac: AccountMac) -> some View {
        let held = account.heldOffline(mac)
        return LabeledContent {
            Button {
                removing = mac
            } label: {
                Text("Remove…", bundle: .module)
            }
            .disabled(!account.canRemove(mac) || account.isBusy)
            .help(Text(verbatim: AccountWords.removeHelp(mac, heldUntil: held)))
            .accessibilityLabel(Text(verbatim: AccountWords.remove(mac)))
            .accessibilityIdentifier("settings.account.macs.remove.\(mac.id)")
        } label: {
            Text(verbatim: mac.name)
            let detail = AccountWords.mac(mac, heldUntil: held)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .foregroundStyle(.primary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.account.macs.\(mac.id)")
    }
}
