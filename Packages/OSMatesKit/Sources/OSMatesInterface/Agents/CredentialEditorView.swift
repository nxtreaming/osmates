import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The value goes from a secure field to osmatesd and is never shown or read back (ADR-0160 point 2).
public struct CredentialEditorView: View {
    public static let idealSize = CGSize(width: 540, height: 640)
    public static let minimumSize = CGSize(width: 460, height: 420)

    private let model: CredentialsModel
    private let perform: @MainActor (RecoveryAction) -> Void
    private let done: @MainActor () -> Void
    @State private var editor: CredentialEditor
    @State private var value = ""
    @State private var isSaving = false

    public init(
        model: CredentialsModel, editor: CredentialEditor, perform: @escaping @MainActor (RecoveryAction) -> Void,
        done: @escaping @MainActor () -> Void
    ) {
        self.model = model
        self.perform = perform
        self.done = done
        _editor = State(initialValue: editor)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if editor.isNew {
                        TextField(text: $editor.name, prompt: Text(verbatim: "github")) {
                            Text("Name", bundle: .module)
                        }
                        .accessibilityIdentifier("credential.name")
                        FieldProblem(editor.problem(of: .name))
                    } else {
                        ReadableRow(Text("Name", bundle: .module)) {
                            Text(verbatim: editor.name)
                        }
                    }
                } header: {
                    Text(verbatim: CredentialWords.editorTitle(editor))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                } footer: {
                    if editor.isNew {
                        Text("Lower-case letters, digits, hyphens and underscores.", bundle: .module)
                    }
                }
                ForEach($editor.uses) { $use in
                    UseSection(use: $use, problem: editor.problem(of: .use(use.id)), removable: editor.uses.count > 1) {
                        editor.removeUse(use.id)
                    }
                }
                Section {
                    Button(String(localized: "Add Host", bundle: .module)) { editor.addUse() }
                        .disabled(!editor.canAddUse)
                        .accessibilityIdentifier("credential.addHost")
                } footer: {
                    Text(
                        "The value goes only to these hosts, over HTTPS. A host is an exact name; add :port for a port other than 443.",
                        bundle: .module)
                }
                Section {
                    TextField(text: $editor.variable, prompt: Text(verbatim: "GH_TOKEN")) {
                        Text("Variable", bundle: .module)
                    }
                    .accessibilityIdentifier("credential.variable")
                    FieldProblem(editor.problem(of: .variable))
                } footer: {
                    Text("Programs OSMates starts in a machine find the placeholder in this variable.", bundle: .module)
                }
                valueSection
            }
            .formStyle(.grouped)
            Divider()
            // Under the form and above the buttons, so it shows however far the form scrolled.
            if let problem = editor.problem {
                ExplanationView(CredentialWords.performable(problem)) { perform($0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top])
                    .accessibilityIdentifier("credential.problem")
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                Button(saveTitle) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!editor.canSave(value: value) || isSaving)
                    .accessibilityIdentifier("credential.save")
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("credential.sheet")
        // Nothing of the value outlives the sheet.
        .onDisappear { value = "" }
    }

    @ViewBuilder private var valueSection: some View {
        Section {
            if !editor.isNew, !editor.changesUses {
                Toggle(isOn: $editor.replacesValue) {
                    Text("Replace the Value", bundle: .module)
                }
                .accessibilityIdentifier("credential.replaceValue")
            }
            if editor.takesValue {
                SecureField(text: $value, prompt: Text("Required", bundle: .module)) {
                    Text("Value", bundle: .module)
                }
                .accessibilityIdentifier("credential.value")
                FieldProblem(editor.problem(of: .value, value: value))
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !editor.isNew, editor.changesUses {
                    Text("Changing where it goes takes its value again.", bundle: .module)
                }
                Text(
                    "The value goes to your Keychain and is never shown again. A machine you grant it to holds only a placeholder.",
                    bundle: .module)
            }
        }
    }

    private var saveTitle: String {
        editor.isNew ? String(localized: "Add", bundle: .module) : String(localized: "Save", bundle: .module)
    }

    private func close() {
        value = ""
        done()
    }

    private func save() {
        isSaving = true
        Task {
            var saving = editor
            let saved =
                editor.isNew ? await model.add(&saving, value: value) : await model.change(&saving, value: value)
            editor = saving
            isSaving = false
            if saved {
                close()
            }
        }
    }
}

private struct UseSection: View {
    @Binding var use: CredentialEditor.Use
    let problem: CredentialError?
    let removable: Bool
    let remove: () -> Void

    var body: some View {
        Section {
            TextField(text: $use.host, prompt: Text(verbatim: "api.github.com")) {
                Text("Host", bundle: .module)
            }
            .accessibilityIdentifier("credential.host")
            Picker(selection: $use.place) {
                ForEach(CredentialEditor.Place.allCases, id: \.self) { place in
                    Text(verbatim: CredentialWords.kind(place)).tag(place)
                }
            } label: {
                Text("Sent As", bundle: .module)
            }
            .accessibilityIdentifier("credential.place")
            switch use.place {
            case .header:
                TextField(text: $use.field, prompt: Text(verbatim: "Authorization")) {
                    Text("Header Field", bundle: .module)
                }
                .accessibilityIdentifier("credential.field")
                TextField(text: $use.prefix, prompt: Text("None", bundle: .module)) {
                    Text("Before the Value", bundle: .module)
                }
                .accessibilityIdentifier("credential.prefix")
            case .query:
                TextField(text: $use.parameter, prompt: Text(verbatim: "key")) {
                    Text("Parameter", bundle: .module)
                }
                .accessibilityIdentifier("credential.parameter")
            case .basic:
                EmptyView()
            }
            FieldProblem(problem)
            if removable {
                Button(String(localized: "Remove Host", bundle: .module), action: remove)
                    .accessibilityIdentifier("credential.removeHost")
            }
        } footer: {
            if use.place == .basic {
                Text(
                    "The program in the machine names the user, and sends the placeholder as its password.",
                    bundle: .module)
            }
        }
    }
}

// In the words osmatesd would refuse the field with.
struct FieldProblem: View {
    private let problem: CredentialError?

    init(_ problem: CredentialError?) {
        self.problem = problem
    }

    var body: some View {
        if let problem {
            Label {
                Text(verbatim: problem.description)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "xmark.octagon.fill")
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("credential.fieldProblem")
        }
    }
}
