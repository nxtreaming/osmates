import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The name, the tools and how long it lasts; once made, its secret this once with Copy (ADR-0150 point 8).
public struct NewTokenSheet: View {
    public static let minimumWidth: CGFloat = 380
    public static let idealWidth: CGFloat = 440

    @Environment(RemoteSettingsModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var profile = AgentProfile.operator
    @State private var expires = false
    @State private var days = 30
    @State private var isMaking = false

    public init(name: String = "") {
        _name = State(initialValue: name)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                if let created = model.created {
                    made(created)
                } else {
                    form
                }
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding()
        }
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        // Done is the default once the token shows; Cancel answers Escape before.
        .onExitCommand(perform: model.created == nil ? nil : { dismiss() })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.remote.tokenSheet")
    }

    private var form: some View {
        Section {
            TextField(text: $name, prompt: Text("The client it is for", bundle: .module)) {
                Text("Name", bundle: .module)
            }
            .accessibilityIdentifier("settings.remote.tokenName")
            Picker(selection: $profile) {
                ForEach(AgentProfile.ordered, id: \.self) { profile in
                    Text(verbatim: profile.title).tag(profile)
                }
            } label: {
                Text("Tools", bundle: .module)
            }
            .accessibilityIdentifier("settings.remote.tokenProfile")
            Toggle(isOn: $expires) {
                Text("Expires", bundle: .module)
            }
            if expires {
                Stepper(value: $days, in: RemoteToken.days) {
                    Text("After ^[\(days) day](inflect: true)", bundle: .module)
                }
            }
        } header: {
            Text("New Token", bundle: .module)
        } footer: {
            Text(verbatim: profile.detail)
                .foregroundStyle(.primary)
        }
    }

    private func made(_ created: RemoteTokenCreated) -> some View {
        Section {
            Text(verbatim: created.secret)
                .font(.body.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.remote.secret")
            ButtonRow(alignment: .trailing) {
                Button {
                    copyToPasteboard(created.secret)
                } label: {
                    Text("Copy Token", bundle: .module)
                }
                .accessibilityIdentifier("settings.remote.copyToken")
                Button {
                    copyToPasteboard(RemoteSettingsModel.header(for: created.secret))
                } label: {
                    Text("Copy Header", bundle: .module)
                }
                .accessibilityIdentifier("settings.remote.copyHeader")
            }
        } header: {
            Text("Token “\(created.token.name)”", bundle: .module)
        } footer: {
            Text("Copy it now: OSMates keeps only a hash of it and can’t show it again.", bundle: .module)
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            if isMaking {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Making the token", bundle: .module))
            }
            Spacer()
            if model.created == nil {
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    isMaking = true
                    Task {
                        await model.createToken(named: name, profile: profile, days: expires ? days : nil)
                        isMaking = false
                    }
                } label: {
                    Text("Make Token", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isMaking)
                .accessibilityIdentifier("settings.remote.makeToken")
            } else {
                Button {
                    dismiss()
                } label: {
                    Text("Done", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings.remote.done")
            }
        }
    }
}
