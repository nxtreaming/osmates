import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The machine ID to make a file for on the account's page, and the import, which osmatesd checks (ADR-0164 point 18).
struct ActivateWithoutInternetSheet: View {
    static let minimumWidth: CGFloat = 400
    static let idealWidth: CGFloat = 480
    // The account's page names it osmates-offline-<12 hex digits>.jwt.
    static let activationFile = UTType(filenameExtension: "jwt", conformingTo: .data) ?? .data

    @Environment(AccountModel.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var choosesFile = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text(
                        "On a computer or phone with internet, sign in at account.osmates.com and choose Account > Macs > Add a Mac without internet. Enter this Mac’s machine ID there, then import the file it makes.",
                        bundle: .module
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.account.activate.steps")
                    if let machineID = account.status?.machineID {
                        LabeledContent {
                            Button {
                                copyToPasteboard(machineID)
                            } label: {
                                Text("Copy", bundle: .module)
                            }
                            .help(Text("Copy the machine ID to paste it on account.osmates.com", bundle: .module))
                            .accessibilityIdentifier("settings.account.machineID.copy")
                        } label: {
                            Text("Machine ID", bundle: .module)
                            Text(verbatim: AccountWords.lines(of: machineID))
                                .font(.body.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.account.machineID")
                        }
                    }
                } header: {
                    Text("Activate Without Internet", bundle: .module)
                } footer: {
                    Text(
                        "The machine ID is derived from this Mac’s hardware UUID, which never leaves the Mac. The file holds this Mac’s plan, and its place on the account, until the day it names.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if account.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Importing the Activation File", bundle: .module))
                }
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("settings.account.activate.cancel")
                Button {
                    choosesFile = true
                } label: {
                    Text("Import Activation File…", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(account.isBusy)
                .accessibilityIdentifier("settings.account.activate.import")
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: [Self.activationFile]) { result in
            guard case .success(let file) = result else { return }
            Task {
                if await account.importFile(at: file) {
                    dismiss()
                }
            }
        }
        .accountFailure(account)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.account.activateSheet")
    }
}
