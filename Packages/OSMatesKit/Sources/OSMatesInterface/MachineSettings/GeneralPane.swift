import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The machine's name, which changes at any time, also while it runs, and its host name, which changes in a sheet while
// it is shut down, as Sharing settings shows a Mac's Local Hostname (ADR-0235); then what it reaches past its disks,
// with Isolate… (ADR-0243).
struct GeneralPane: View {
    let model: MachineSettingsModel
    @State private var isEditingHostName = false

    var body: some View {
        Form {
            NameSection(model: model)
            Section {
                LabeledContent {
                    HStack {
                        Text(verbatim: model.hostName ?? "")
                            .monospaced()
                            .textSelection(.enabled)
                            .foregroundStyle(.primary)
                        Button {
                            isEditingHostName = true
                        } label: {
                            Text("Edit…", bundle: .module)
                        }
                        .disabled(!model.canChangeHostName || model.applying.contains(.hostName))
                        .help(String(localized: "Change the machine’s host name", bundle: .module))
                        .accessibilityIdentifier("settings.hostName.edit")
                    }
                } label: {
                    Text(MachineSettingsItem.hostName.title)
                }
                .accessibilityIdentifier("settings.hostName")
                .settingsItem(.hostName)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let waits = MachineSettingsWords.hostNameWaits(model) {
                        Text(verbatim: waits)
                    }
                    Text(verbatim: MachineNameWords.hostNameFooter(system: model.configuration?.operatingSystem))
                }
                .foregroundStyle(.primary)
            }
            if let reach = model.reach {
                ReachSection(model: model, reach: reach)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isEditingHostName) {
            HostNameSheet(model: model)
        }
    }
}

// Sent on Return or when the field loses focus, as Processor Name is.
private struct NameSection: View {
    let model: MachineSettingsModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        Section {
            TextField(text: $text) {
                Text(MachineSettingsItem.name.title)
            }
            .focused($isFocused)
            .onSubmit(commit)
            .disabled(model.configuration == nil || model.applying.contains(.name))
            .accessibilityIdentifier("settings.name")
            .settingsItem(.name)
            if let error = model.error(of: .name) {
                NameProblemLabel(error: error)
            }
        }
        .onChange(of: model.configuration?.name, initial: true) { text = model.configuration?.name ?? "" }
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
    }

    private func commit() {
        let text = text
        Task { await model.setName(text) }
    }
}

// osmatesd's refusal of a name in the app's words, any other as the setting's problem.
struct NameProblemLabel: View {
    let error: any Error

    var body: some View {
        if let words = MachineNameWords.problem(of: error) {
            Label {
                Text(verbatim: words)
            } icon: {
                Image(systemName: "xmark.octagon.fill")
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
            }
            .accessibilityIdentifier("settings.nameProblem")
        } else {
            SettingProblem(error)
        }
    }
}

// One field, its text selected: Change on Return once the host name is new and has a host name's shape, Cancel on
// Escape. osmatesd's refusal, a taken name, shows under the field.
struct HostNameSheet: View {
    static let minimumWidth: CGFloat = 380
    static let idealWidth: CGFloat = 440

    let model: MachineSettingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var selection: TextSelection?
    @State private var refusal: (any Error)?
    @State private var isChanging = false
    @FocusState private var focused: Bool

    init(model: MachineSettingsModel) {
        self.model = model
        let hostName = model.hostName ?? ""
        _text = State(initialValue: hostName)
        _selection = State(initialValue: TextSelection(range: hostName.startIndex..<hostName.endIndex))
    }

    var body: some View {
        Form {
            Section {
                TextField(text: $text, selection: $selection) {
                    Text(MachineSettingsItem.hostName.title)
                }
                .focused($focused)
                .onSubmit(change)
                .accessibilityIdentifier("settings.hostName.field")
                if let shown {
                    Label {
                        Text(verbatim: shown)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityIdentifier("settings.hostName.problem")
                }
            } header: {
                Text(MachineSettingsItem.hostName.title)
            } footer: {
                Text("Lowercase letters, digits and hyphens.", bundle: .module)
                    .foregroundStyle(.primary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: Self.minimumWidth, idealWidth: Self.idealWidth)
        .presentationSizing(.fitted)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Change", bundle: .module), action: change)
                    .disabled(!canChange)
                    .accessibilityIdentifier("settings.hostName.change")
            }
        }
        .onChange(of: text) { refusal = nil }
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.hostName.sheet")
    }

    private var problem: MachineRequestProblem? {
        model.hostNameProblem(text)
    }

    private var shown: String? {
        if let refusal { return MachineNameWords.problem(of: refusal) ?? Explanation(refusal).description }
        // A field just emptied says nothing until it holds something.
        guard !text.isEmpty, let problem else { return nil }
        return MachineNameWords.problem(problem.reason)
    }

    private var canChange: Bool {
        !isChanging && problem == nil && text != model.hostName
    }

    private func change() {
        guard canChange else { return }
        let hostName = text
        isChanging = true
        Task {
            let took = await model.setHostName(hostName)
            isChanging = false
            if took {
                dismiss()
            } else {
                refusal = model.error(of: .hostName)
            }
        }
    }
}
