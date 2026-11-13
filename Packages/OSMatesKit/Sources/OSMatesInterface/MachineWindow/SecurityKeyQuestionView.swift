import OSMatesDomain
import SwiftUI

// The security key's sheet on the machine window: the site, the machine and the account, which the person picks
// among several, then Touch ID or the Mac's password after the action button (ADR-0199).
public struct SecurityKeyQuestionView: View {
    let question: SecurityKeyQuestion
    let isVerifying: Bool
    let cancel: () -> Void
    let confirm: (Int?) -> Void
    @State private var account = 0

    public init(
        question: SecurityKeyQuestion, isVerifying: Bool, cancel: @escaping () -> Void,
        confirm: @escaping (Int?) -> Void
    ) {
        self.question = question
        self.isVerifying = isVerifying
        self.cancel = cancel
        self.confirm = confirm
    }

    private var accounts: [String] {
        if case .signIn(_, let accounts) = question.purpose, accounts.count > 1 { accounts } else { [] }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: "key.horizontal.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: SecurityKeyWords.title(question.purpose))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: SecurityKeyWords.message(question))
                        .fixedSize(horizontal: false, vertical: true)
                    if !accounts.isEmpty {
                        Picker(selection: $account) {
                            ForEach(accounts.indices, id: \.self) { index in
                                Text(verbatim: SecurityKeyWords.account(accounts[index])).tag(index)
                            }
                        } label: {
                            Text("Account", bundle: .module)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        .accessibilityIdentifier("securityKey.account")
                    }
                    Text(verbatim: SecurityKeyWords.confirms)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                if isVerifying {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Waiting for Touch ID or your password", bundle: .module))
                }
                Spacer()
                Button(action: cancel) {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("securityKey.cancel")
                Button(role: question.purpose == .erase ? .destructive : nil) {
                    confirm(accounts.isEmpty ? nil : account)
                } label: {
                    Text(verbatim: SecurityKeyWords.action(question.purpose))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isVerifying)
                .accessibilityIdentifier("securityKey.confirm")
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 420, maxWidth: 520)
    }
}
