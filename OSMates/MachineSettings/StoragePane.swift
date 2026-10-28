import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

struct StoragePane: View {
    let model: MachineSettingsModel
    @State private var sizeText = ""
    @FocusState private var sizeFocused: Bool

    private var growth: DiskGrowthModel { model.storage }

    var body: some View {
        Form {
            Section {
                if let size = growth.currentSize {
                    LabeledContent("Size", value: CreationText.size(size))
                }
                if let disk = model.info?.disk {
                    LabeledContent("On This Mac", value: CreationText.bytes(disk.allocated))
                }
                LabeledContent("New Size") {
                    HStack {
                        TextField("New Size", text: $sizeText)
                            .labelsHidden()
                            .frame(width: 80)
                            .multilineTextAlignment(.trailing)
                            .focused($sizeFocused)
                            .onSubmit { commitSize() }
                            .accessibilityIdentifier("settings.diskSize")
                        Text("GB")
                        Stepper(
                            "New Size",
                            onIncrement: { growth.proposedSize = growth.stepped(by: 1) },
                            onDecrement: { growth.proposedSize = growth.stepped(by: -1) }
                        )
                        .labelsHidden()
                        .accessibilityIdentifier("settings.diskSizeStepper")
                    }
                }
                .disabled(growth.availability != .canGrow)
                if let available = model.info?.disk?.volumeAvailable {
                    Text("This Mac has \(CreationText.bytes(available)) available.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if growth.isGrowing {
                    ProgressView(value: growth.progress?.fraction) {
                        Text(growth.progress?.message.description ?? String(localized: "Growing the disk…"))
                    }
                    Button("Cancel") { Task { await growth.cancel() } }
                } else {
                    Button("Grow Disk…") { confirm() }
                        .disabled(growth.availability != .canGrow || growth.proposedSize == growth.currentSize)
                        .accessibilityIdentifier("settings.growDisk")
                }
                ErrorText(error: growth.problem)
                if let result = growth.result, !result.askedGuestAgain {
                    Text("The disk grew to \(CreationText.size(result.after)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Disk")
            } footer: {
                if let note = StorageText.note(growth.availability, of: model.name) {
                    Text(note)
                        .foregroundStyle(.secondary)
                }
            }
            if growth.guestStep != .none, let system = model.configuration?.operatingSystem {
                Section("System Volume") {
                    Text(StorageText.step(growth.guestStep, system: system))
                        .accessibilityIdentifier("settings.guestStep")
                    if case .failed = growth.guestStep {
                        Button("Try Again at Next Start") { Task { await growth.askGuestAgain() } }
                            .disabled(model.isRunning)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: growth.proposedSize, initial: true) { showSize() }
        .onChange(of: sizeFocused) { _, focused in
            if !focused { commitSize() }
        }
    }

    private func showSize() {
        sizeText = SettingsText.gigabytes(growth.proposedSize)
    }

    private func commitSize() {
        guard sizeText != SettingsText.gigabytes(growth.proposedSize) else { return }
        growth.commitSize(sizeText)
        showSize()
    }

    private func confirm() {
        guard let current = growth.currentSize, let system = model.configuration?.operatingSystem else { return }
        let size = growth.proposedSize
        Task {
            if await Confirmation.ask(
                String(localized: "Grow the disk of \(model.name) to \(CreationText.size(size))?"),
                detail: String(
                    localized: """
                        A disk can’t be made smaller. Reverting to a snapshot taken before brings back \
                        \(CreationText.size(current)). \(StorageText.atNextStart(system))
                        """),
                action: String(localized: "Grow"), style: .ordinary, on: NSApp.keyWindow)
            {
                await growth.grow()
            }
        }
    }
}

enum StorageText {
    static func note(_ availability: DiskGrowthModel.Availability, of name: String) -> String? {
        switch availability {
        case .stopFirst: String(localized: "Shut down \(name) to change its disk size.")
        case .suspended: String(localized: "\(name) is suspended: resume it and shut it down to change its disk size.")
        case .busy: String(localized: "\(name)’s disk is being changed; wait for it or cancel it.")
        case .noRoom: String(localized: "This Mac has too little room for the disk to grow.")
        case .atMaximum:
            String(
                localized:
                    "The disk is at its largest size, \(CreationText.size(MachineConfiguration.maximumDiskSize)).")
        case .canGrow, .unavailable: nil
        }
    }

    static func atNextStart(_ system: GuestOperatingSystem) -> String {
        switch system {
        case .windows: String(localized: "Windows grows C: to fill the disk at its next start.")
        case .linux: String(localized: "Linux grows its root file system to fill the disk at its next start.")
        case .macOS:
            String(
                localized: """
                    macOS grows its system container to fill the disk at its next start, through the OSMates agent. \
                    Without the agent, run “sudo diskutil apfs resizeContainer <APFS Container> 0” in the guest, with \
                    the container “diskutil info /” names.
                    """)
        }
    }

    static func step(_ step: DiskGrowthModel.GuestStep, system: GuestOperatingSystem) -> String {
        switch step {
        case .none: ""
        case .atNextStart: atNextStart(system)
        case .waiting(let reason):
            String(localized: "The system volume did not grow yet: \(reason). It tries again at the next start.")
        case .failed(let reason):
            String(localized: "The system volume did not grow: \(reason).")
        }
    }
}
