import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// No button takes Return, so Return never grants; osmatesd checks the machine's network access (ADR-0160 point 4).
public struct CredentialGrantView: View {
    public static let idealSize = CGSize(width: 500, height: 420)
    public static let minimumSize = CGSize(width: 440, height: 340)

    private let model: CredentialsModel
    private let machines: [(id: VirtualMachineID, name: String)]
    private let perform: @MainActor (RecoveryAction) -> Void
    private let done: @MainActor () -> Void
    @State private var editor: CredentialGrantEditor
    @State private var isSaving = false

    public init(
        model: CredentialsModel, editor: CredentialGrantEditor, machines: [(id: VirtualMachineID, name: String)],
        perform: @escaping @MainActor (RecoveryAction) -> Void, done: @escaping @MainActor () -> Void
    ) {
        self.model = model
        self.machines = machines
        self.perform = perform
        self.done = done
        _editor = State(initialValue: editor)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    credentialPicker
                    machinePicker
                } header: {
                    Text(verbatim: title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                } footer: {
                    Text(verbatim: footer)
                }
                Section {
                    Picker(selection: $editor.length) {
                        ForEach(CredentialGrantEditor.Length.allCases, id: \.self) { length in
                            Text(verbatim: CredentialWords.length(length)).tag(length)
                        }
                    } label: {
                        Text("Lasts", bundle: .module)
                    }
                    .accessibilityIdentifier("credentialGrant.length")
                    Toggle(isOn: $editor.includesClones) {
                        Text("Clones Keep It", bundle: .module)
                    }
                    .accessibilityIdentifier("credentialGrant.clones")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("A time counts from now.", bundle: .module)
                        if model.renews(editor) {
                            Text("Granting again keeps the placeholder the machine has.", bundle: .module)
                        }
                        Text("A machine made with the agent sandbox preset never keeps it.", bundle: .module)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            if let problem = editor.problem {
                ExplanationView(CredentialWords.performable(problem)) { perform($0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
                    .accessibilityIdentifier("credentialGrant.problem")
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) { done() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Grant", bundle: .module)) { save() }
                    .disabled(!editor.canSave || isSaving)
                    .accessibilityIdentifier("credentialGrant.save")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("credentialGrant.sheet")
    }

    private var credential: CredentialSummary? {
        editor.credential.flatMap(model.credential)
    }

    private var machineName: String? {
        editor.machine.map { id in machines.first { $0.id == id }?.name ?? id.description }
    }

    private var title: String {
        if model.renews(editor), let credential, let machineName {
            return String(localized: "Grant “\(credential.name)” to “\(machineName)” Again", bundle: .module)
        }
        if editor.fixesMachine, !editor.fixesCredential, let machineName {
            return String(localized: "Grant a Credential to “\(machineName)”", bundle: .module)
        }
        return credential.map { String(localized: "Grant “\($0.name)”", bundle: .module) }
            ?? String(localized: "Grant a Credential", bundle: .module)
    }

    private var footer: String {
        let machine = machineName.map { "“\($0)”" } ?? String(localized: "The machine", bundle: .module)
        guard let variable = credential?.variable else {
            return String(
                localized:
                    "\(machine) holds only a placeholder. Its network access must allow each of the credential’s hosts.",
                bundle: .module)
        }
        return String(
            localized:
                "\(machine) holds only a placeholder, in \(variable). Its network access must allow each of the credential’s hosts.",
            bundle: .module)
    }

    @ViewBuilder private var credentialPicker: some View {
        if editor.fixesCredential, let credential {
            ReadableRow(Text("Credential", bundle: .module)) {
                Text(verbatim: credential.name)
            }
        } else {
            Picker(selection: $editor.credential) {
                Text("Choose…", bundle: .module).tag(CredentialID?.none)
                ForEach(model.credentials, id: \.id) { credential in
                    Text(verbatim: credential.name).tag(CredentialID?.some(credential.id))
                }
            } label: {
                Text("Credential", bundle: .module)
            }
            .accessibilityIdentifier("credentialGrant.credential")
        }
    }

    @ViewBuilder private var machinePicker: some View {
        if editor.fixesMachine, let machineName {
            ReadableRow(Text("Machine", bundle: .module)) {
                Text(verbatim: machineName)
            }
        } else {
            Picker(selection: $editor.machine) {
                Text("Choose…", bundle: .module).tag(VirtualMachineID?.none)
                ForEach(machines, id: \.id) { machine in
                    Text(verbatim: machine.name).tag(VirtualMachineID?.some(machine.id))
                }
            } label: {
                Text("Machine", bundle: .module)
            }
            .accessibilityIdentifier("credentialGrant.machine")
        }
    }

    private func save() {
        isSaving = true
        Task {
            var saving = editor
            let saved = await model.grant(&saving)
            editor = saving
            isSaving = false
            if saved {
                done()
            }
        }
    }
}
