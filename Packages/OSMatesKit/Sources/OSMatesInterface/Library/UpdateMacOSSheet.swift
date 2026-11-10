import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Update macOS…: what Software Update offers the machine, the account's password when OSMates keeps none, then the
// save and the install as one job, which goes on when the sheet closes (ADR-0133). Software Update's titles are the
// guest's words, shown escaped (ADR-0102); osmatesd's sentences show as it gives them.
public struct UpdateMacOSSheet: View {
    public static let minimumWidth: CGFloat = 420
    public static let idealWidth: CGFloat = 480

    // The first model stays for the sheet's life, as the library's view draws again.
    @State private var model: UpdateMacOSModel
    private let account: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var passwordFocused: Bool

    public init(model: UpdateMacOSModel, account: String?) {
        _model = State(initialValue: model)
        self.account = account
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    content
                } header: {
                    Text("Update macOS in “\(model.machine)”", bundle: .module)
                } footer: {
                    Text(
                        "OSMates saves the machine as a snapshot first and installs nothing if it can’t. macOS then restarts the machine to install, which can take 30 minutes or more.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
            }
            .formStyle(.grouped)
            Divider()
            ButtonRow(alignment: .trailing) {
                buttons
            }
            .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        // Cancel answers Escape before the install; Close after it.
        .onExitCommand(perform: model.offersUpdate ? nil : { dismiss() })
        .task { await model.list() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.updateMacOSSheet")
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .listing:
            working(model.progress ?? String(localized: "Checking for macOS updates…", bundle: .module))
        case .listed(let result):
            offer(result)
        case .needsPassword(let result):
            offer(result)
            SecureField(text: $model.password) {
                if let account {
                    Text("Password of “\(account)”", bundle: .module)
                } else {
                    Text("Password", bundle: .module)
                }
            }
            .textContentType(.password)
            .focused($passwordFocused)
            .onAppear { passwordFocused = true }
            .accessibilityIdentifier("updateMacOS.password")
            Text(
                "OSMates keeps the password in your Keychain and gives it to Software Update in the machine.",
                bundle: .module
            )
            .fixedSize(horizontal: false, vertical: true)
        case .installing(let result):
            offer(result)
            working(model.progress ?? String(localized: "Saving the machine…", bundle: .module))
            Text("The update goes on in the machine if you close this.", bundle: .module)
                .fixedSize(horizontal: false, vertical: true)
        case .finished(let result):
            Text(verbatim: result.text.description)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("updateMacOS.outcome")
        case .failed(let explanation):
            ExplanationView(explanation)
                .accessibilityIdentifier("updateMacOS.problem")
        }
    }

    @ViewBuilder private func offer(_ result: MacOSUpdateResult) -> some View {
        ReadableRow(Text("Installed", bundle: .module)) {
            Text(verbatim: "macOS \(result.version)")
        }
        if let update = result.update {
            ReadableRow(Text("Update", bundle: .module)) {
                Text(verbatim: GuestText.inlineEscaped(update.title))
            }
            .accessibilityIdentifier("updateMacOS.update")
            if let size = update.size {
                ReadableRow(Text("Download", bundle: .module)) {
                    Text(verbatim: Formats.fileSize(size))
                }
            }
        } else {
            Text(verbatim: result.text.description)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("updateMacOS.upToDate")
        }
        if result.update != nil, let upgrade = result.upgrade?.version {
            Label {
                Text(
                    "macOS \(upgrade.description) is offered as an upgrade. Install it from System Settings in the machine.",
                    bundle: .module)
            } icon: {
                Image(systemName: "info.circle")
            }
        }
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var buttons: some View {
        if model.offersUpdate {
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Update", bundle: .module)) {
                Task { await model.install() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canInstall)
            .accessibilityIdentifier("updateMacOS.update.button")
        } else {
            Button(String(localized: "Close", bundle: .module)) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }
}
