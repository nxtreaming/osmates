import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// CPUs, memory, an engine machine's processor name and a Linux machine's Rosetta and Secure Boot, which change only
// while the machine is shut down (ADR-0079, ADR-0096, ADR-0134, ADR-0167).
struct HardwarePane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                ResourceField(
                    Text("CPUs", bundle: .module),
                    processors: Binding(
                        get: { model.configuration?.cpuCount ?? model.processorRange.lowerBound },
                        set: { count in Task { await model.setProcessors(count) } }),
                    in: model.processorRange
                )
                .disabled(!model.isHardwareEditable)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.processors")
                SettingProblem(model.error(of: .processors))
                ResourceField(
                    Text("Memory", bundle: .module),
                    size: Binding(
                        get: { model.configuration?.memorySize ?? model.memoryRange.lowerBound },
                        set: { size in Task { await model.setMemory(size) } }),
                    in: model.memoryRange
                )
                .disabled(!model.isHardwareEditable)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.memory")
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
            if model.processorName != nil {
                ProcessorNameSection(model: model)
            }
            if model.hasRosetta {
                Section {
                    Toggle(
                        isOn: Binding(get: { model.rosetta }, set: { on in Task { await model.setRosetta(on) } })
                    ) {
                        Text("Run x86_64 Programs with Rosetta", bundle: .module)
                    }
                    .disabled(!model.isHardwareEditable)
                    .accessibilityIdentifier("settings.rosetta")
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
                        Text("Secure Boot", bundle: .module)
                    }
                    .disabled(!model.isHardwareEditable || model.applying.contains(.secureBoot))
                    .accessibilityIdentifier("settings.secureBoot")
                    SettingProblem(model.error(of: .secureBoot))
                } footer: {
                    Text(
                        "The firmware starts only a boot loader signed with Apple’s default keys, such as the shim of Debian, Ubuntu or Fedora, and most distributions then load only signed kernel modules. Turn it off to start an unsigned loader or kernel module.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("settings.secureBootFooter")
                }
            }
        }
        .formStyle(.grouped)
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
                Text("Processor Name", bundle: .module)
            }
            .focused($isFocused)
            .onSubmit(commit)
            .disabled(!model.isHardwareEditable || model.applying.contains(.processorName))
            .accessibilityIdentifier("settings.processorName")
            SettingProblem(model.error(of: .processorName))
        } footer: {
            Text("Windows shows this name from the machine’s next start.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .onChange(of: model.processorName, initial: true) { text = model.processorName ?? "" }
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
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
