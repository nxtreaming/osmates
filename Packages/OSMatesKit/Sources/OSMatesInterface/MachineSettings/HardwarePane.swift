import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// CPUs, memory, an engine machine's processor name, a Windows machine's firmware, a Linux machine's Rosetta and Secure
// Boot, and nested virtualization, which change only while the machine is shut down (ADR-0079, ADR-0096, ADR-0134,
// ADR-0167, ADR-0172, ADR-0205).
struct HardwarePane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                ResourceField(
                    Text(MachineSettingsItem.processors.title),
                    processors: Binding(
                        get: { model.configuration?.cpuCount ?? model.processorRange.lowerBound },
                        set: { count in Task { await model.setProcessors(count) } }),
                    in: model.processorRange
                )
                .disabled(!model.isHardwareEditable)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.processors")
                .settingsItem(.processors)
                SettingProblem(model.error(of: .processors))
                ResourceField(
                    Text(MachineSettingsItem.memory.title),
                    size: Binding(
                        get: { model.configuration?.memorySize ?? model.memoryRange.lowerBound },
                        set: { size in Task { await model.setMemory(size) } }),
                    in: model.memoryRange
                )
                .disabled(!model.isHardwareEditable)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.memory")
                .settingsItem(.memory)
                SettingProblem(model.error(of: .memory))
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if let waits = MachineSettingsWords.hardwareWaits(model) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: waits)
                                .accessibilityIdentifier("settings.hardwareWaits")
                            Spacer()
                            if model.offersShutDown {
                                Button {
                                    Task { await model.shutDown() }
                                } label: {
                                    Text("Shut Down", bundle: .module)
                                }
                                .disabled(model.applying.contains(.shutDown))
                                .accessibilityIdentifier("settings.shutDown")
                            }
                        }
                        SettingProblem(model.error(of: .shutDown))
                    }
                    if let limits = model.limits {
                        Text(verbatim: MachineSettingsWords.limits(limits))
                    }
                }
                .foregroundStyle(.primary)
            }
            if let engine = model.engine {
                EngineSection(engine: engine, facts: model.engineFacts)
            }
            if model.processorName != nil {
                ProcessorNameSection(model: model)
            }
            if model.firmware.isOffered {
                FirmwareSection(model: model)
            }
            if model.hasRosetta {
                Section {
                    Toggle(
                        isOn: Binding(get: { model.rosetta }, set: { on in Task { await model.setRosetta(on) } })
                    ) {
                        Text(MachineSettingsItem.rosetta.title)
                    }
                    .disabled(!model.isHardwareEditable)
                    .accessibilityIdentifier("settings.rosetta")
                    .settingsItem(.rosetta)
                    SettingProblem(model.error(of: .rosetta))
                    if let note = model.rosettaNote {
                        Label {
                            Text(verbatim: MachineSettingsWords.rosetta(note))
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("settings.rosettaNote")
                    }
                } footer: {
                    Text(
                        "Linux programs built for Intel processors run through Rosetta. Programs that load libraries need their x86_64 libraries in the machine.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.rosettaFooter")
                }
            }
            if model.hasSecureBoot {
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { model.secureBoot }, set: { on in Task { await model.setSecureBoot(on) } })
                    ) {
                        Text(MachineSettingsItem.secureBoot.title)
                    }
                    .disabled(
                        !model.isHardwareEditable || model.applying.contains(.secureBoot)
                            || model.secureBootNeedsMacOS == .off
                    )
                    .accessibilityIdentifier("settings.secureBoot")
                    .settingsItem(.secureBoot)
                    SettingProblem(model.error(of: .secureBoot))
                    if let note = model.secureBootNeedsMacOS {
                        MacOSRefusal(MachineSettingsWords.secureBoot(note))
                            .accessibilityIdentifier("settings.secureBootNote")
                    }
                } footer: {
                    Text(
                        "The firmware starts only a boot loader signed with Apple’s default keys, such as the shim of Debian, Ubuntu or Fedora, and most distributions then load only signed kernel modules. Turn it off to start an unsigned loader or kernel module.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.secureBootFooter")
                }
            }
            if model.offersNestedVirtualization {
                NestedVirtualizationSection(model: model)
            }
        }
        .formStyle(.grouped)
    }
}

// Offered where this Mac gives it, and shown while it is on anywhere, so that it can go off (ADR-0205).
private struct NestedVirtualizationSection: View {
    let model: MachineSettingsModel

    var body: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { model.nestedVirtualization },
                    set: { on in Task { await model.setNestedVirtualization(on) } })
            ) {
                Text(MachineSettingsItem.nestedVirtualization.title)
            }
            .disabled(!model.isHardwareEditable || model.applying.contains(.nestedVirtualization))
            .accessibilityIdentifier("settings.nestedVirtualization")
            .settingsItem(.nestedVirtualization)
            SettingProblem(model.error(of: .nestedVirtualization))
            if model.nestedVirtualizationIsUnavailable {
                Label {
                    Text(
                        "This Mac doesn’t offer nested virtualization. Turn it off to start the machine.",
                        bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.nestedVirtualizationNote")
            }
        } footer: {
            Text(
                "Lets the machine run its own hypervisor, such as WSL2 in Windows or KVM in Linux. Needs a Mac with an M3 chip or later.",
                bundle: .module
            )
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.nestedVirtualizationFooter")
        }
    }
}

// The build the machine's firmware is, and its update between a BitLocker suspend and resume, which asks first; a
// failure's actions run here (ADR-0172).
private struct FirmwareSection: View {
    enum Question: Hashable {
        case update, withoutAgent
        case revert(SnapshotReference)
    }

    let model: MachineSettingsModel
    @State private var question: Question?

    private var firmware: FirmwareUpdateModel { model.firmware }

    var body: some View {
        Section {
            LabeledContent {
                Text(verbatim: MachineSettingsWords.firmware(firmware.current))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.firmwareVersion")
            } label: {
                Text(MachineSettingsItem.firmware.title)
            }
            if firmware.isUpdating {
                LabeledContent {
                    Button {
                        Task { await firmware.cancel() }
                    } label: {
                        Text("Cancel", bundle: .module)
                    }
                    .disabled(firmware.job == nil)
                } label: {
                    ProgressView {
                        if let message = firmware.progress?.message {
                            Text(verbatim: message.description)
                        } else {
                            Text("Updating the Firmware…", bundle: .module)
                        }
                    }
                }
            } else {
                Button {
                    question = .update
                } label: {
                    Text("Update Firmware…", bundle: .module)
                }
                .disabled(firmware.availability != .canUpdate)
                .accessibilityIdentifier("settings.updateFirmware")
            }
            if let explanation = firmware.explanation {
                ExplanationView(explanation, perform: perform)
                    .accessibilityIdentifier("settings.firmwareProblem")
            }
            if let result = firmware.result {
                Text(verbatim: MachineSettingsWords.firmwareResult(result))
                    .accessibilityIdentifier("settings.firmwareUpdated")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let waits = MachineSettingsWords.firmwareWaits(firmware.availability, of: model.name) {
                    Text(verbatim: waits)
                        .accessibilityIdentifier("settings.firmwareWaits")
                }
                if let offered = firmware.offered {
                    Text(verbatim: MachineSettingsWords.firmwareOffered(offered))
                }
            }
            .foregroundStyle(.primary)
        }
        .settingsItem(.firmware)
        .alert(
            Text(verbatim: title(of: question)),
            isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            presenting: question
        ) { asked in
            switch asked {
            case .update:
                Button {
                    Task { await firmware.start(withoutAgent: false) }
                } label: {
                    Text("Update", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
            case .withoutAgent:
                Button(role: .destructive) {
                    Task { await firmware.start(withoutAgent: true) }
                } label: {
                    Text("Update Without Asking Windows", bundle: .module)
                }
            case .revert(let snapshot):
                Button(role: .destructive) {
                    Task { await firmware.revert(to: snapshot) }
                } label: {
                    Text("Revert", bundle: .module)
                }
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { asked in
            switch asked {
            case .update: Text(verbatim: MachineSettingsWords.firmwareDetail)
            case .withoutAgent: Text(verbatim: MachineSettingsWords.withoutAgentDetail)
            case .revert: Text(verbatim: MachineSettingsWords.revertDetail)
            }
        }
    }

    private func title(of question: Question?) -> String {
        switch question {
        case .update, nil: MachineSettingsWords.firmwareQuestion(of: model.name)
        case .withoutAgent: MachineSettingsWords.withoutAgentQuestion(of: model.name)
        case .revert(let snapshot): MachineSettingsWords.revertQuestion(of: model.name, to: snapshot.name)
        }
    }

    private func perform(_ action: RecoveryAction) {
        switch action {
        case .updateFirmwareWithoutAgent: question = .withoutAgent
        case .revert(_, let snapshot): question = .revert(snapshot)
        case .start: Task { await firmware.startMachine() }
        case .shutDown: Task { await model.shutDown() }
        default: break
        }
    }
}

// A Linux machine's footer says what its engine gave it and took away, against the other engine.
private struct EngineSection: View {
    let engine: VirtualMachineEngineKind
    let facts: EngineFacts?

    var body: some View {
        Section {
            LabeledContent {
                Text(verbatim: LibraryWords.engine(engine))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.engine")
            } label: {
                Text(MachineSettingsItem.engine.title)
            }
        } footer: {
            if let facts {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Chosen when the machine was created.", bundle: .module)
                    if let note = LibraryWords.engineNote(facts) {
                        Text(verbatim: note)
                            .accessibilityIdentifier("settings.engineNote")
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .settingsItem(.engine)
    }
}

// The name the guest reads for its processor, sent on Return or when the field loses focus; clones keep it.
private struct ProcessorNameSection: View {
    let model: MachineSettingsModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        Section {
            TextField(text: $text) {
                Text(MachineSettingsItem.processorName.title)
            }
            .focused($isFocused)
            .onSubmit(commit)
            .disabled(!model.isHardwareEditable || model.applying.contains(.processorName))
            .accessibilityIdentifier("settings.processorName")
            .settingsItem(.processorName)
            SettingProblem(model.error(of: .processorName))
        } footer: {
            footer.foregroundStyle(.primary)
        }
        .onChange(of: model.processorName, initial: true) { text = model.processorName ?? "" }
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
    }

    // A Linux machine on the engine has a processor to name too (ADR-0187).
    private var footer: Text {
        model.configuration?.operatingSystem == .windows
            ? Text("Windows shows this name from the machine’s next start.", bundle: .module)
            : Text("The guest sees this name from the machine’s next start.", bundle: .module)
    }

    private func commit() {
        let typed = text
        guard typed != model.processorName else { return }
        Task {
            await model.setProcessorName(typed)
            if model.error(of: .processorName) == nil {
                text = model.processorName ?? typed
            }
        }
    }
}

// What this Mac's macOS lacks for a setting, under its switch, as nested virtualization's note (ADR-0221).
struct MacOSRefusal: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
