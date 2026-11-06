import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// CPUs, memory and a Linux machine's Rosetta, which change only while the machine is shut down (ADR-0079, ADR-0134).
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
        }
        .formStyle(.grouped)
    }
}
