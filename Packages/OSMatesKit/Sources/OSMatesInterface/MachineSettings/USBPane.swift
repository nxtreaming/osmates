import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The devices the person gave OSMates in macOS's Virtual Machine Accessories menu, and the ones the machine remembers.
// No app can ask for a device, so the pane points to that menu (ADR-0191).
struct USBPane: View {
    @Bindable var model: MachineUSBModel
    let machine: String

    var body: some View {
        Form {
            if let listing = model.listing {
                if listing.availability != .ready {
                    Section {
                        Label {
                            Text(verbatim: listing.availability.sentence)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                                .accessibilityHidden(true)
                        }
                        .accessibilityIdentifier("settings.usb.availability")
                    }
                    .settingsItem(member: .usbDevices)
                }
                Section {
                    if model.devices.isEmpty {
                        ContentUnavailableView {
                            Label {
                                Text("No USB Devices", bundle: .module)
                            } icon: {
                                Image(systemName: "cable.connector")
                            }
                        } description: {
                            Text(
                                "Choose a device for OSMates in the Virtual Machine Accessories menu, in the menu bar while a machine runs.",
                                bundle: .module)
                        }
                        .accessibilityIdentifier("settings.usb.none")
                    } else {
                        ForEach(model.devices) { entry in
                            USBDeviceRow(model: model, entry: entry)
                        }
                    }
                } header: {
                    Text(MachineSettingsItem.usbDevices.title)
                } footer: {
                    Text(
                        "A device goes to OSMates once you choose it in the Virtual Machine Accessories menu. An attached device is remembered and attached again whenever it comes back.",
                        bundle: .module
                    )
                    .foregroundStyle(.secondary)
                }
                .settingsItem(.usbDevices)
                if !model.away.isEmpty {
                    Section {
                        ForEach(model.away, id: \.key) { remembered in
                            USBRememberedRow(model: model, remembered: remembered)
                        }
                    } header: {
                        Text("Remembered", bundle: .module)
                    }
                    .settingsItem(member: .usbDevices)
                }
                if let failure = model.failure {
                    Section {
                        SettingProblem(failure)
                    }
                    .settingsItem(member: .usbDevices)
                }
            } else if let problem = model.readProblem {
                ContentUnavailableView {
                    Label {
                        Text("USB Devices Unavailable", bundle: .module)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                } description: {
                    Text(verbatim: Explanation(problem).description)
                } actions: {
                    Button {
                        Task { await model.load() }
                    } label: {
                        Text("Try Again", bundle: .module)
                    }
                }
                .settingsItem(.usbDevices)
            } else {
                ProgressView {
                    Text("Loading USB Devices", bundle: .module)
                }
                .settingsItem(.usbDevices)
            }
        }
        .formStyle(.grouped)
        .task { await model.follow() }
        .alert(
            Text(
                "Attach “\(model.confirming?.label ?? "")” to “\(machine)”?", bundle: .module,
                comment: "A device with isochronous endpoints, by its name, and the machine"),
            isPresented: Binding(get: { model.confirming != nil }, set: { if !$0 { model.confirming = nil } }),
            presenting: model.confirming
        ) { entry in
            Button {
                Task { await model.attach(entry, confirmed: true) }
            } label: {
                Text("Attach", bundle: .module)
            }
            Button(role: .cancel) {
                model.confirming = nil
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { entry in
            Text(verbatim: entry.warnings.map(\.sentence).joined(separator: " "))
        }
    }
}

private struct USBDeviceRow: View {
    let model: MachineUSBModel
    let entry: USBDeviceEntry

    var body: some View {
        LabeledContent {
            if model.changing.contains(entry.id) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Changing “\(entry.label)”", bundle: .module))
            } else if entry.attached {
                Button {
                    Task { await model.detach(entry) }
                } label: {
                    Text("Detach", bundle: .module)
                }
                .accessibilityLabel(Text("Detach “\(entry.label)”", bundle: .module))
            } else if entry.refusal == nil {
                Button {
                    Task { await model.attach(entry) }
                } label: {
                    Text("Attach", bundle: .module)
                }
                .disabled(!model.takesDevices)
                .accessibilityLabel(Text("Attach “\(entry.label)”", bundle: .module))
            }
        } label: {
            Text(verbatim: entry.label)
            Text(verbatim: USBWords.facts(entry))
            if let refusal = entry.refusal {
                Label {
                    Text(verbatim: USBWords.refusal(refusal))
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
            } else if !entry.attached, !entry.warnings.isEmpty {
                Label {
                    Text(verbatim: entry.warnings.map(\.sentence).joined(separator: " "))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityIdentifier("settings.usb.device.\(entry.device.hexID)")
    }
}

private struct USBRememberedRow: View {
    let model: MachineUSBModel
    let remembered: USBRememberedDevice

    var body: some View {
        LabeledContent {
            if model.forgetting.contains(remembered.key) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Forgetting “\(remembered.key.displayName)”", bundle: .module))
            } else {
                Button {
                    Task { await model.forget(remembered) }
                } label: {
                    Text("Forget", bundle: .module)
                }
                .accessibilityLabel(Text("Forget “\(remembered.key.displayName)”", bundle: .module))
            }
        } label: {
            Text(verbatim: remembered.key.displayName)
            Text(verbatim: remembered.key.description)
        }
    }
}

enum USBWords {
    // "0781:5581, mass storage, SuperSpeed (5 Gb/s or more), attached, remembered": the facts after the name.
    static func facts(_ entry: USBDeviceEntry) -> String {
        var facts = [entry.device.hexID]
        facts += entry.device.classes.prefix(3).map(\.name)
        if let speed = entry.device.speed { facts.append(speed.words) }
        if entry.attached { facts.append(String(localized: "attached", bundle: .module)) }
        if entry.remembered { facts.append(String(localized: "remembered", bundle: .module)) }
        return facts.joined(separator: ", ")
    }

    static func refusal(_ refusal: USBRefusal) -> String {
        let reason = refusal.reason
        return reason.prefix(1).uppercased() + reason.dropFirst() + "."
    }
}
