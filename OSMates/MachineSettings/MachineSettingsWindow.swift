import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// One window per machine with its settings in panes. A per-machine window has no toolbar panes, which only the app's
// Settings scene builds, so the panes are a sidebar (ADR-0079).
struct MachineSettingsWindow: View {
    static let id = "machine-settings"

    let machine: VirtualMachineID
    @Environment(\.daemon) private var daemon
    @Environment(WindowRequests.self) private var requests
    @Environment(ServiceRegistration.self) private var registration
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var model: MachineSettingsModel?

    var body: some View {
        Group {
            if let model, model.isLoaded {
                MachineSettingsView(model: model)
            } else if let problem = model?.connectionProblem {
                DaemonUnavailableView(problem: problem)
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 640, minHeight: 440)
        .task(id: machine) {
            guard let daemon else { return }
            let model = MachineSettingsModel(
                machine: machine, service: daemon.service, jobs: daemon.jobs, memory: MachineSettingsMemory(),
                requestedPane: requests.takePane(of: machine), recordings: daemon.recordings, access: daemon.access,
                registration: registration)
            self.model = model
            await model.run()
            if model.isGone {
                // Also over a sheet or an alert: nothing of a deleted machine is left to save.
                withTransaction(\.dismissBehavior, .destructive) {
                    dismissWindow(id: Self.id, value: machine)
                }
            }
        }
        .onChange(of: requests.panes) {
            if let pane = requests.takePane(of: machine) {
                model?.pane = pane
            }
        }
        // Otherwise SwiftUI hands its links to the library window, which comes forward instead.
        .handlesExternalEvents(preferring: [link], allowing: [link])
        .onOpenURL { url in
            guard let link = AppLink(url), link.machine == machine, case .settings(let pane) = link.destination else {
                return
            }
            if let pane {
                requests.requestPane(pane, of: machine)
            }
            openWindow(id: Self.id, value: machine)
        }
    }

    private var link: String {
        AppLink(machine: machine, destination: .settings(pane: nil)).url.absoluteString
    }
}

struct MachineSettingsView: View {
    @Bindable var model: MachineSettingsModel

    var body: some View {
        TabView(selection: $model.pane) {
            Tab("Hardware", systemImage: "cpu", value: MachineSettingsPane.hardware) {
                HardwarePane(model: model)
            }
            Tab("Storage", systemImage: "internaldrive", value: MachineSettingsPane.storage) {
                StoragePane(model: model)
            }
            Tab("Display", systemImage: "display", value: MachineSettingsPane.display) {
                DisplayPane(model: model)
            }
            if model.hasSound {
                Tab("Sound", systemImage: "speaker.wave.2", value: MachineSettingsPane.sound) {
                    SoundPane(model: model)
                }
            }
            Tab("Power", systemImage: "powersleep", value: MachineSettingsPane.power) {
                PowerPane(model: model)
            }
            Tab("Network", systemImage: "network", value: MachineSettingsPane.network) {
                NetworkPane(model: model)
            }
            Tab("Sharing", systemImage: "folder", value: MachineSettingsPane.sharing) {
                SharingPane(model: model)
            }
            Tab("Snapshots", systemImage: "clock.arrow.circlepath", value: MachineSettingsPane.snapshots) {
                SnapshotPolicyPane(model: model)
            }
            Tab("Agents", systemImage: "person.badge.key", value: MachineSettingsPane.agents) {
                AgentsPane(model: model)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .navigationTitle(model.name)
        .navigationSubtitle(SettingsText.pane(model.pane))
        .alert(
            "The setting did not change",
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.failure.map { Explanation($0).description } ?? "")
        }
    }
}

// Processors, memory, an engine machine's processor name and a Linux machine's Rosetta, which change only while the
// machine is shut down.
struct HardwarePane: View {
    let model: MachineSettingsModel
    @State private var memoryText = ""
    @FocusState private var memoryFocused: Bool
    @State private var processorNameText = ""
    @FocusState private var processorNameFocused: Bool

    var body: some View {
        Form {
            Section {
                LabeledContent("Processors") {
                    Stepper(
                        value: Binding(
                            get: { model.configuration?.cpuCount ?? 1 },
                            set: { count in Task { await model.setProcessors(count) } }),
                        in: model.processorRange
                    ) {
                        Text((model.configuration?.cpuCount ?? 0).formatted())
                    }
                    .accessibilityIdentifier("settings.processors")
                }
                ErrorText(error: model.error(of: .processors))
                LabeledContent("Memory") {
                    HStack {
                        TextField("Memory", text: $memoryText)
                            .labelsHidden()
                            .frame(width: 80)
                            .multilineTextAlignment(.trailing)
                            .focused($memoryFocused)
                            .onSubmit { commitMemory() }
                            .accessibilityIdentifier("settings.memory")
                        Text("GB")
                        Stepper(
                            "Memory",
                            onIncrement: { step(1) },
                            onDecrement: { step(-1) }
                        )
                        .labelsHidden()
                    }
                }
                ErrorText(error: model.error(of: .memory))
                if let limits = model.limits {
                    Text(SettingsText.host(limits))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.processorName != nil {
                    LabeledContent("Processor Name") {
                        TextField("Processor Name", text: $processorNameText)
                            .labelsHidden()
                            .focused($processorNameFocused)
                            .onSubmit { commitProcessorName() }
                            .accessibilityIdentifier("settings.processorName")
                    }
                    ErrorText(error: model.error(of: .processorName))
                    Text("Windows shows it from the machine’s next start.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.hasRosetta {
                    Toggle(
                        "Run x86_64 programs with Rosetta",
                        isOn: Binding(
                            get: { model.rosetta },
                            set: { on in Task { await model.setRosetta(on) } })
                    )
                    .accessibilityIdentifier("settings.rosetta")
                    ErrorText(error: model.error(of: .rosetta))
                    Text(
                        "Linux programs built for Intel processors run through Rosetta. Programs that load libraries need their x86_64 libraries in the guest."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let note = model.rosettaNote {
                        RosettaNoteText(note: note)
                    }
                }
            } footer: {
                if model.isRunning {
                    Text("Shut down \(model.name) to change its hardware.")
                        .foregroundStyle(.secondary)
                } else if model.isSuspended {
                    Text("\(model.name) is suspended: resume it and shut it down to change its hardware.")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!model.isHardwareEditable)
            if let machine = model.configuration {
                Section {
                    LabeledContent("System", value: CreationText.system(machine.operatingSystem))
                    LabeledContent("Created", value: machine.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let origin = machine.origin {
                        LabeledContent(
                            "Cloned From", value: origin.snapshot.map { "\(origin.name), \($0)" } ?? origin.name)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.configuration?.memorySize, initial: true) { showMemory() }
        .onChange(of: memoryFocused) { _, focused in
            if !focused { commitMemory() }
        }
        .onChange(of: model.processorName, initial: true) { showProcessorName() }
        .onChange(of: processorNameFocused) { _, focused in
            if !focused { commitProcessorName() }
        }
    }

    private func showProcessorName() {
        processorNameText = model.processorName ?? ""
    }

    private func commitProcessorName() {
        let text = processorNameText
        guard text != model.processorName else { return }
        Task {
            await model.commitProcessorName(text)
            showProcessorName()
        }
    }

    private func showMemory() {
        guard let size = model.configuration?.memorySize else { return }
        memoryText = SettingsText.gigabytes(size)
    }

    private func commitMemory() {
        let text = memoryText
        guard text != model.configuration.map({ SettingsText.gigabytes($0.memorySize) }) else { return }
        Task {
            await model.commitMemory(text)
            showMemory()
        }
    }

    private func step(_ steps: Int) {
        let bytes = model.steppedMemory(by: steps)
        Task {
            await model.setMemory(bytes)
            showMemory()
        }
    }
}

// The sizes that fit this Mac's screen, at the machine's scale, and Retina on Windows (ADR-0044).
struct DisplayPane: View {
    let model: MachineSettingsModel
    @State private var showsCustom = false
    @State private var width = ""
    @State private var height = ""

    var body: some View {
        Form {
            if let display = model.configuration?.display {
                Section {
                    LabeledContent("Current", value: CreationText.display(display))
                    Picker(
                        "Size",
                        selection: Binding(
                            get: { sizes.first { $0.sameSize(as: display) } },
                            set: { size in
                                if let size {
                                    Task {
                                        await model.setDisplay(
                                            width: size.width, height: size.height, scale: size.scale)
                                    }
                                }
                            })
                    ) {
                        if !sizes.contains(where: { $0.sameSize(as: display) }) {
                            Text(CreationText.display(display)).tag(DisplaySpec?.none)
                        }
                        ForEach(sizes, id: \.self) { size in
                            Text(CreationText.display(size)).tag(Optional(size))
                        }
                    }
                    .accessibilityIdentifier("settings.displaySize")
                    Button("Custom…") {
                        width = String(display.width)
                        height = String(display.height)
                        showsCustom = true
                    }
                    if model.offersRetina {
                        Toggle(
                            "Retina",
                            isOn: Binding(
                                get: { display.scale == 2 },
                                set: { retina in Task { await model.setRetina(retina) } }))
                        Text("Windows takes a new scale the next time someone signs in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ErrorText(error: model.error(of: .display))
                } footer: {
                    if model.isSuspended {
                        Text("\(model.name) is suspended: resume it to change its display.")
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(model.applying.contains(.display) || model.isSuspended)
            } else {
                Text("\(model.name) has no display; reach it with ssh or `osmates vm exec`.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsCustom) {
            Form {
                TextField("Width", text: $width)
                TextField("Height", text: $height)
            }
            .formStyle(.grouped)
            .frame(width: 300)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showsCustom = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Change") {
                        showsCustom = false
                        Task { await model.commitDisplay(width: width, height: height) }
                    }
                }
            }
        }
    }

    private var sizes: [DisplaySpec] {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        return model.displaySizes(screenWidth: Int(screen.width), screenHeight: Int(screen.height))
    }
}

// Private NAT, or a shared or host-only network machines join by name; the MAC address stays (ADR-0010, ADR-0148).
struct NetworkPane: View {
    let model: MachineSettingsModel
    @State private var showsNewNetwork = false
    @State private var newNetwork = ""

    var body: some View {
        Form {
            Section {
                Picker(
                    "Network",
                    selection: Binding(
                        get: { model.network.network?.mode },
                        set: { mode in Task { await model.setNetwork(mode.map(model.network(for:)) ?? .nat) } })
                ) {
                    Text("Private (NAT)").tag(NetworkSpec.Mode?.none)
                    Text("Shared with other machines").tag(NetworkSpec.Mode?.some(.shared))
                    Text("Host-only").tag(NetworkSpec.Mode?.some(.hostOnly))
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("settings.network")
                if let network = model.network.network {
                    Picker(
                        network.mode == .hostOnly ? "Host-Only Network" : "Shared Network",
                        selection: Binding(
                            get: { network.name },
                            set: { picked in Task { await model.setNetwork(NetworkChoice(network.mode, name: picked)) }
                            })
                    ) {
                        ForEach(model.knownNetworks(network.mode), id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .accessibilityIdentifier("settings.network.name")
                    Button("New Network…") { showsNewNetwork = true }
                    Text(
                        network.mode == .hostOnly
                            ? "Machines on it reach each other and this Mac, not the internet."
                            : "Machines on it reach each other, this Mac and the internet."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(
                        "Machines on it lose their connection for a few seconds, and get new addresses, when OSMates’ background service restarts."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                ErrorText(error: model.error(of: .network))
            } footer: {
                if model.isRunning {
                    Text("Shut down \(model.name) to change its network.")
                        .foregroundStyle(.secondary)
                } else if model.isSuspended {
                    Text("\(model.name) is suspended: resume it and shut it down to change its network.")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!model.isHardwareEditable)
            NetworkAccessSection(model: model)
            Section {
                if let address = model.configuration?.network?.macAddress {
                    LabeledContent("MAC Address") {
                        Text(address.description)
                            .textSelection(.enabled)
                    }
                }
                LabeledContent("Addresses") {
                    if let addresses = model.info?.agent?.guest?.addresses, !addresses.isEmpty {
                        Text(addresses.map(\.address).joined(separator: ", "))
                            .textSelection(.enabled)
                    } else {
                        Text(model.isRunning ? "None yet" : "Shown while the machine runs")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // Forwards change through the command line and agents, which ask the person for each (ADR-0084).
            Section {
                if model.forwards.isEmpty {
                    Text("None")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.forwards, id: \.forward.key) { status in
                    LabeledContent {
                        ForwardState(status: status)
                    } label: {
                        Text(AgentText.forward(status.forward))
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("Forwarded Ports")
            } footer: {
                Text(
                    """
                    Only this Mac reaches them. Change them with `osmates vm set \(model.name) --forward` or \
                    `--unforward`.
                    """
                )
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsNewNetwork) {
            Form {
                TextField("Name", text: $newNetwork)
            }
            .formStyle(.grouped)
            .frame(width: 300)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showsNewNetwork = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        showsNewNetwork = false
                        let name = newNetwork.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        let mode = model.network.network?.mode ?? .shared
                        Task { await model.setNetwork(NetworkChoice(mode, name: name)) }
                    }
                }
            }
        }
    }

}

private struct ForwardState: View {
    let status: ForwardStatus

    var body: some View {
        switch status.state {
        case .listening where status.connections > 0:
            Text("Listening, ^[\(status.connections) connection](inflect: true)")
        case .listening:
            Text("Listening")
        case .unavailable(let reason):
            Text("Not listening: \(reason)")
                .foregroundStyle(.red)
        case .stopped:
            Text("Once running")
                .foregroundStyle(.secondary)
        }
    }
}

// The clipboard on Windows machines, and shares on every machine (ADR-0043, ADR-0045, ADR-0082). The worker opens a
// share's folder, so macOS may ask the person about OSMatesWorker.
struct SharingPane: View {
    let model: MachineSettingsModel
    @State private var showsImporter = false
    @State private var selectedShare: String?

    var body: some View {
        Form {
            Section("Clipboard") {
                if model.offersClipboard, let machine = model.configuration {
                    Picker(
                        "Share the Clipboard",
                        selection: Binding(
                            get: { machine.clipboard },
                            set: { sharing in Task { await model.setClipboard(sharing) } })
                    ) {
                        ForEach(ClipboardSharing.allCases, id: \.self) { sharing in
                            Text(SettingsText.clipboard(sharing)).tag(sharing)
                        }
                    }
                    .accessibilityIdentifier("settings.clipboard")
                    ErrorText(error: model.error(of: .clipboard))
                } else {
                    Text("Available for Windows machines.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Shared Folders") {
                if model.offersShares {
                    List(selection: $selectedShare) {
                        ForEach(model.shares) { row in
                            ShareRowView(row: row, model: model)
                                .tag(row.id)
                        }
                    }
                    .frame(minHeight: 120)
                    .accessibilityLabel("Shared Folders")
                    HStack(spacing: 0) {
                        Button {
                            showsImporter = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(Text("Add Shared Folder"))
                        Button {
                            if let name = selectedShare { Task { await model.removeShare(name) } }
                        } label: {
                            Image(systemName: "minus")
                        }
                        .disabled(selectedShare == nil)
                        .accessibilityLabel(Text("Remove Shared Folder"))
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    ErrorText(error: model.error(of: .newShare))
                    if model.error(of: .newShare) != nil {
                        Text(
                            "If macOS denied the folder, allow OSMatesWorker in System Settings > Privacy & Security > Files and Folders."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Text("OSMatesWorker may ask for access to a folder you add.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Shared folders are available for machines in the library.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            Task { await model.addShare(folder: folder) }
        }
    }
}

struct ShareRowView: View {
    let row: MachineSettingsModel.ShareRow
    let model: MachineSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(row.share.name)
                Text(row.share.folder.path(percentEncoded: false))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if row.id == model.addingShare?.name.lowercased() {
                    Text("Adding…")
                        .foregroundStyle(.secondary)
                } else if row.isApplying {
                    Text("Applying…")
                        .foregroundStyle(.secondary)
                } else {
                    Toggle(
                        "Read Only",
                        isOn: Binding(
                            get: { row.share.readOnly },
                            set: { readOnly in Task { await model.setReadOnly(readOnly, of: row.share.name) } }))
                }
            }
            if let problem = row.problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let unmounted = row.unmounted {
                Text("The guest has not mounted it: \(unmounted)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ErrorText(error: model.error(of: .share(row.id)))
        }
    }
}

// When osmatesd snapshots the machine by itself, and how many it keeps (ADR-0079).
struct SnapshotPolicyPane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Before reverting", isOn: binding(\.beforeReverting))
                Picker("While running", selection: binding(\.schedule)) {
                    Text("Never").tag(SnapshotSchedule.never)
                    Text("Every hour").tag(SnapshotSchedule.hourly)
                    Text("Every day").tag(SnapshotSchedule.daily)
                }
                Toggle("Include memory", isOn: binding(\.includesMemory))
                LabeledContent("Keep") {
                    Stepper(value: binding(\.keep), in: SnapshotPolicy.keepRange) {
                        Text("\(model.policy.keep) of each kind")
                    }
                    .accessibilityIdentifier("settings.keep")
                }
                ErrorText(error: model.error(of: .policy))
            } header: {
                Text("Automatic Snapshots")
            } footer: {
                Text(
                    "Automatic snapshots use about \(CreationText.bytes(model.automaticSnapshotsSize)). An agent’s session always begins with a snapshot of the disks, and the last 3 are kept. A machine’s first start on a new version of OSMates begins with one too, and Keep counts those."
                )
                .foregroundStyle(.secondary)
            }
            .disabled(model.configuration?.isEphemeral != false)
        }
        .formStyle(.grouped)
        .onChange(of: model.keepConfirmation) { _, confirmation in
            guard let confirmation else { return }
            Task {
                if await Confirmation.ask(
                    String(localized: "Keep \(confirmation.policy.keep) of each kind?"),
                    detail: String(
                        localized:
                            "\(confirmation.deletes) automatic snapshots of \(model.name) are deleted now. You can’t undo this action."
                    ),
                    action: String(localized: "Delete Snapshots"), style: .withoutDefault, on: NSApp.keyWindow)
                {
                    await model.confirmKeep()
                } else {
                    model.keepConfirmation = nil
                }
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<SnapshotPolicy, Value>) -> Binding<Value> {
        Binding(
            get: { model.policy[keyPath: path] },
            set: { value in
                var policy = model.policy
                policy[keyPath: path] = value
                Task { await model.setPolicy(policy) }
            })
    }
}

// An error under the control it is about.
struct ErrorText: View {
    let error: (any Error)?

    var body: some View {
        if let error {
            Text(SettingsText.failure(error))
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

// OSMates never installs Rosetta: the person runs Apple's command (ADR-0134).
struct RosettaNoteText: View {
    let note: MachineSettingsModel.RosettaNote

    var body: some View {
        Group {
            switch note {
            case .notInstalled:
                Text("Rosetta for Linux isn’t installed on this Mac.")
            case .notSupported:
                Text("This Mac doesn’t support Rosetta for Linux.")
            case .savedMemoryNeedsIt(.notInstalled):
                Text(
                    "Its saved memory has Rosetta, which isn’t installed on this Mac, so it starts only from its disk.")
            case .savedMemoryNeedsIt:
                Text("Its saved memory has Rosetta, which this Mac doesn’t support, so it starts only from its disk.")
            case .guestFailed(let reason):
                Text("The guest didn’t set up Rosetta: \(reason)")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("settings.rosettaNote")
    }
}

enum SettingsText {
    static func pane(_ pane: MachineSettingsPane) -> String {
        switch pane {
        case .hardware: String(localized: "Hardware")
        case .storage: String(localized: "Storage")
        case .display: String(localized: "Display")
        case .sound: String(localized: "Sound")
        case .power: String(localized: "Power")
        case .network: String(localized: "Network")
        case .sharing: String(localized: "Sharing")
        case .snapshots: String(localized: "Snapshots")
        case .agents: String(localized: "Agents")
        }
    }

    static func host(_ limits: ResourceLimits) -> String {
        String(
            localized:
                "This Mac has \(limits.hostProcessors) cores and \(CreationText.size(limits.hostMemory)) of memory. This machine may have \(limits.cpuCounts.lowerBound) to \(limits.cpuCounts.upperBound) processors and \(CreationText.size(limits.memorySizes.lowerBound)) to \(CreationText.size(limits.memorySizes.upperBound))."
        )
    }

    // Whole GiB without decimals, else two.
    static func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / Double(1 << 30)
        return value == value.rounded() ? String(Int(value)) : String(format: "%.2f", value)
    }

    static func failure(_ error: any Error) -> String {
        switch error as? SettingsInputProblem {
        case .memory(let text):
            String(localized: "“\(text)” is not an amount of memory, such as 8 GB or 512 MB.")
        case .diskSize(let text):
            String(localized: "“\(text)” is not a disk size, such as 96 GB.")
        case .displaySize(let width, let height):
            String(localized: "“\(width)” × “\(height)” is not a size in whole pixels.")
        case nil:
            Explanation(error).description
        }
    }

    static func clipboard(_ sharing: ClipboardSharing) -> String {
        switch sharing {
        case .off: String(localized: "Off")
        case .toGuest: String(localized: "Mac to machine")
        case .toMac: String(localized: "Machine to Mac")
        case .both: String(localized: "Both ways")
        }
    }
}
