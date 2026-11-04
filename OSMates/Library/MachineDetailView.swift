import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// While it runs: addresses, agent, engine load (ADR-0076) and the worker's memory (ADR-0149).
struct MachineDetailView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(WindowRequests.self) private var requests
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    let item: LibraryEntry

    var body: some View {
        Form {
            Section {
                ThumbnailView(item: item, thumbnail: model.thumbnails[item.id], maxPixelSize: 960)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                LabeledContent("System", value: system)
                LabeledContent("State", value: CreationText.state(item.state))
                if case .failed(let detail) = item.state, let words = failureWords ?? detail {
                    Label(words, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    failureButtons
                } else if let wait = item.macOSWait {
                    Label(wait.description, systemImage: "hourglass")
                        .foregroundStyle(.secondary)
                    Button("Cancel Start") { Task { await model.cancelStart(item) } }
                        .accessibilityIdentifier("library.cancelStart")
                } else if case .paused(let reason?) = item.state {
                    Label(reason, systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                } else if case .suspended(let suspension, let detail) = item.state {
                    if let suspension {
                        LabeledContent("Saved") {
                            Text(suspension.savedAt, format: .dateTime)
                        }
                        LabeledContent("Saved Memory", value: CreationText.size(suspension.bytes))
                    }
                    if let words = failureWords ?? detail {
                        Label(words, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        failureButtons
                    }
                }
                switch item.shownNetwork {
                case .off?:
                    LabeledContent("Network", value: String(localized: "No Network"))
                // Its network access took the network off: until a restart for an allowlist (ADR-0086).
                case .detached?:
                    LabeledContent("Network", value: String(localized: "Network Off Until Restart"))
                case .restricted(.blocked)?:
                    LabeledContent("Network", value: String(localized: "Network Blocked"))
                case let network?:
                    Label(String(describing: network), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                case nil:
                    EmptyView()
                }
            }
            if let machine = item.configuration {
                if let locale = machine.source?.macOSLocale {
                    MacOSLocaleSection(locale: locale)
                }
                if let setup = machine.source?.windows {
                    WindowsSetupSection(setup: setup)
                }
                Section("Resources") {
                    LabeledContent("CPUs", value: machine.cpuCount.formatted())
                    LabeledContent("Memory", value: CreationText.size(machine.memorySize))
                    LabeledContent("Disk", value: disk(machine))
                    if let space = info?.space {
                        LabeledContent("Total on This Mac", value: CreationText.bytes(space.bundle.allocated))
                            .help(
                                "The machine’s bundle: its disk, snapshots, saved memory and firmware. Blocks a snapshot shares with the disk count in both; the Snapshots window says what deleting one frees."
                            )
                    }
                    if let compaction = item.compaction {
                        LabeledContent("Compacting") {
                            HStack {
                                ProgressView(value: compaction.fraction)
                                    .frame(maxWidth: 160)
                                Button("Cancel") { Task { await model.cancelCompaction(item) } }
                            }
                        }
                    } else if info?.disk?.isFragmented == true {
                        Label(
                            "Fragmented: snapshots and clones pause it longer", systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.secondary)
                        if item.canCompact {
                            Button("Compact Disk…") { Task { await Confirmation.compact(item, in: model) } }
                        }
                    }
                    if let export = item.export {
                        LabeledContent("Exporting") {
                            HStack {
                                ProgressView(value: export.fraction)
                                    .frame(maxWidth: 160)
                                    .help(export.message)
                                Button("Cancel") { Task { await model.cancelExport(item) } }
                            }
                        }
                        .accessibilityIdentifier("library.export.progress")
                    }
                    LabeledContent("Display", value: CreationText.display(item.display))
                }
                if let disks = info?.dataDisks, !disks.isEmpty {
                    // The disks an import brought besides the machine's own (ADR-0147 point 7).
                    Section("Disks") {
                        LabeledContent("Disk 1", value: disk(machine))
                        ForEach(disks, id: \.number) { other in
                            LabeledContent(String(localized: "Disk \(other.number)")) {
                                Text(
                                    verbatim:
                                        "\(CreationText.bytes(other.allocated)) of \(CreationText.size(other.size)), from \(ImportProblem.shown(other.from))"
                                )
                            }
                        }
                    }
                    .accessibilityIdentifier("library.disks")
                }
                if item.isInLibrary, !item.isCreation {
                    DiscSection(item: item)
                }
                Section("Account") {
                    LabeledContent("User", value: machine.account.user)
                }
                if item.isInLibrary {
                    MachineSSHSection(item: item)
                }
                if info?.agentNeverAnswered == true {
                    NeverAnsweredSection(system: machine.operatingSystem, imported: machine.imported != nil)
                }
                if let imported = machine.imported {
                    Section("Origin") {
                        Text(verbatim: imported.line)
                            .accessibilityIdentifier("library.imported")
                        if let warning = imported.identityWarning {
                            Text(verbatim: warning)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("Stays Behind") {
                        ForEach(imported.leftBehindLines, id: \.self) { line in
                            Text(verbatim: line)
                                .font(.callout)
                        }
                    }
                    .accessibilityIdentifier("library.staysBehind")
                }
                AgentSection(item: item, info: info)
            } else {
                Section("Resources") {
                    LabeledContent("Display", value: CreationText.display(item.display))
                }
            }
            if item.state == .running, let agent = info?.agent {
                Section("Guest") {
                    if let guest = agent.guest {
                        LabeledContent("Addresses") {
                            if guest.addresses.isEmpty {
                                Text("None yet")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(guest.addresses.map(\.address).joined(separator: ", "))
                                    .textSelection(.enabled)
                            }
                        }
                        LabeledContent("Host Name", value: guest.hostname)
                    }
                    LabeledContent("Guest Agent") {
                        AgentStatusText(agent: agent)
                    }
                    if let locale = agent.locale {
                        GuestLocaleRows(locale: locale, onThisMac: agent.layoutOnThisMac)
                    }
                    if let allowed = agent.session?.isAccessibilityAllowed {
                        if allowed {
                            LabeledContent("Accessibility", value: String(localized: "Allowed"))
                        } else {
                            let pane = agent.guest.flatMap(MacAccessibilityPane.init(guest:))
                            LabeledContent("Accessibility", value: String(localized: "Not Allowed"))
                                .help(
                                    "A person allows OSMates Agent in the machine's \(MacAccessibilityPane.path(of: pane)). Clones of the machine keep it."
                                )
                        }
                    }
                }
            }
            if item.state == .running, let activity = info?.activity {
                Section("Activity") {
                    LabeledContent("Guest CPU", value: activity.guestBusy.formatted(Self.percent))
                        .help("Share of the guest's CPU time it did not spend waiting, over the last 5 seconds.")
                    LabeledContent("Mac CPU", value: activity.macCPU.formatted(Self.percent))
                        .help(
                            "CPU time this machine takes on the Mac, as Activity Monitor counts it: a whole core is 100 percent."
                        )
                    if let watts = activity.watts {
                        LabeledContent(
                            "Power", value: Measurement(value: watts, unit: UnitPower.watts).formatted(Self.power)
                        )
                        .help("Power the machine's process draws on the Mac.")
                    }
                }
            }
            if runsOrIsPaused, let memory = info?.memory {
                MemorySection(memory: memory)
            }
            Section {
                if let machine = item.configuration {
                    LabeledContent("Created", value: machine.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let origin = machine.origin {
                        LabeledContent(
                            "Cloned From", value: origin.snapshot.map { "\(origin.name), \($0)" } ?? origin.name)
                    }
                    if machine.isEphemeral {
                        Text("Temporary: deleted when it stops.")
                            .foregroundStyle(.secondary)
                    }
                    if let snapshots = info?.snapshots, !snapshots.isEmpty {
                        LabeledContent("Snapshots") {
                            Button(snapshotCount(snapshots.count)) {
                                openWindow(id: SnapshotsWindow.id, value: item.id)
                            }
                            .buttonStyle(.link)
                        }
                    }
                    // A temporary machine and one with an owner process end with their run (ADR-0123).
                    if !machine.isEphemeral, machine.owner == nil {
                        LabeledContent("Start at Login") {
                            Button(machine.startsAtLogin == true ? "On" : "Off") {
                                requests.requestPane(.power, of: item.id)
                                openWindow(id: MachineSettingsWindow.id, value: item.id)
                            }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("library.startAtLogin")
                        }
                    }
                } else {
                    Text("Started from a spec file; it is not in the library, and shows while it runs.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(item.name)
    }

    private var info: MachineInfo? {
        model.selectedInfo.flatMap { $0.status.id == item.id ? $0 : nil }
    }

    // "3 (3.1 GB)", once the snapshots' part was counted (ADR-0124).
    private func snapshotCount(_ count: Int) -> String {
        guard let space = info?.space else { return count.formatted() }
        return String(localized: "\(count.formatted()) (\(CreationText.bytes(space.snapshotsTotal.allocated)))")
    }

    // As Finder's Get Info puts a file's size beside what it takes.
    private func disk(_ machine: MachineConfiguration) -> String {
        let size = CreationText.size(machine.diskSize)
        guard let disk = info?.disk else { return size }
        return String(localized: "\(size) (\(CreationText.size(disk.allocated)) on this Mac)")
    }

    private var runsOrIsPaused: Bool {
        switch item.state {
        case .running, .paused: true
        default: false
        }
    }

    private static let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
    private static let power = Measurement<UnitPower>.FormatStyle(
        width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1)))

    // The failure's problem and suggestion, with the guest's words escaped (ADR-0102, ADR-0104).
    private var failureWords: String? {
        item.failure?.description
    }

    @ViewBuilder private var failureButtons: some View {
        if !item.failureActions.isEmpty {
            HStack {
                ForEach(item.failureActions, id: \.self) { action in
                    Button(RecoveryText.title(of: action)) {
                        LibraryActions.perform(action, in: model, openURL: openURL)
                    }
                    .accessibilityIdentifier(RecoveryText.identifier(of: action))
                }
            }
        }
    }

    private var system: String {
        let title = item.systemTitle ?? CreationText.system(item.system)
        guard let build = item.build else { return title }
        return "\(title) (\(build))"
    }
}

// A machine whose agent never answered: Windows with its OSMATES disc (ADR-0117), macOS with OSMates Agent.pkg in My
// Shared Files, an imported Linux machine with the command that installs from its OSMATES disc (ADR-0147), and a Linux
// machine with the one that installs from its seed (ADR-0090).
private struct NeverAnsweredSection: View {
    let system: GuestOperatingSystem
    let imported: Bool

    var body: some View {
        switch (system, imported) {
        case (.windows, _):
            Section("Guest Agent") {
                Text(AgentDisc.windowsNeverAnsweredHint)
                    .accessibilityIdentifier("library.agentInstallWindows")
            }
        case (.macOS, _):
            Section("Guest Agent") {
                Text(AgentDisc.macOSNeverAnsweredHint)
                    .accessibilityIdentifier("library.agentInstallMacOS")
            }
        case (.linux, true):
            // An imported Linux machine's agent is on its OSMATES disc (ADR-0147 point 3).
            command(
                "The guest agent is not installed. Run this as root in the guest:", AgentDisc.linuxInstallCommand)
        case (.linux, false):
            command(
                "The guest agent has never answered: the image may lack cloud-init, or systemd and OpenRC. Run this as root in the guest:",
                CloudInitSeed.manualInstallCommand)
        }
    }

    private func command(_ explanation: LocalizedStringKey, _ command: String) -> some View {
        Section("Guest Agent") {
            Text(explanation)
            LabeledContent {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .help("Copy the command, to type it in the guest")
            } label: {
                Text(verbatim: command)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            .accessibilityIdentifier("library.agentInstallCommand")
        }
    }
}

// Until an agent answers, the guest is booting or has none, and why the connection failed is only help text. An agent
// that answered with a problem, such as a failed update, says so.
private struct AgentStatusText: View {
    let agent: GuestAgentStatus

    var body: some View {
        if agent.guest != nil, let identity = agent.identity {
            Text(identity.description)
        } else if case .updating(let version) = agent.update {
            Text("Updating to \(version)")
                .foregroundStyle(.secondary)
        } else if agent.identity != nil, let problem = agent.problem {
            Text(problem.description)
                .foregroundStyle(.secondary)
        } else {
            Text("Not connected")
                .foregroundStyle(.secondary)
                .help(agent.problem?.description ?? "")
        }
    }
}

// What the guest reads now, through the documented readers; every value is the guest's, a layout named as this Mac
// names its copy (ADR-0125).
private struct GuestLocaleRows: View {
    @Environment(LibraryModel.self) private var library
    let locale: GuestLocaleState
    let onThisMac: Bool?

    var body: some View {
        LabeledContent("Time Zone", value: locale.timeZone)
        if let languages = locale.languages, !languages.isEmpty {
            LabeledContent("Languages", value: languages.map(CreationText.language).formatted(.list(type: .and)))
        }
        if let region = locale.locale {
            LabeledContent("Region", value: CreationText.region(region))
        }
        if let layout = locale.layout {
            LabeledContent("Keyboard") {
                Text(verbatim: library.keyboardLayoutNames[layout] ?? GuestText.escaped(layout))
                    .textSelection(.enabled)
            }
            .task { await library.loadKeyboardLayoutNames() }
            if let kind = locale.inputSourceKind, kind != .layout {
                Text("OSMates pastes text while the machine types through an input method.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if onThisMac == false {
                Text("This Mac lacks the layout, so OSMates pastes text there.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// Over the budget, the toolbar's Shut Down gives the memory back (ADR-0149).
private struct MemorySection: View {
    let memory: MachineMemory

    var body: some View {
        Section("Memory") {
            let used = String(
                localized: "\(MachineMemory.spoken(memory.footprint)) of \(MachineMemory.spoken(memory.budget.bytes))")
            switch memory.budget.engine {
            case .hypervisor:
                LabeledContent("In Use", value: used)
                    .help("The guest's memory and what OSMates needs beside it, as Activity Monitor counts them.")
            case .virtualization:
                LabeledContent("OSMates' Process", value: used)
                    .help(
                        "Virtualization.framework holds the guest's memory in a process of its own, which Activity Monitor lists by the machine's name."
                    )
            }
            if memory.isOverBudget {
                Label(
                    "It passed its budget. Shut it down and start it again to give the memory back.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .accessibilityIdentifier("library.memory.over")
            }
        }
    }
}

// The disc in the machine's DVD drive, while it runs or is shut down; one ISO or CDR file dropped here goes in, before
// the library's own drop, which would open a creator (ADR-0122, ADR-0152).
private struct DiscSection: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry

    var body: some View {
        let block = model.discBlock(of: item)
        Section("Disc") {
            LabeledContent("Drive 1") {
                Text(item.disc.map(DiscFile.name(of:)) ?? String(localized: "None"))
                    .accessibilityIdentifier("library.disc.name")
            }
            HStack {
                Button(item.disc == nil ? "Insert…" : "Change…") {
                    DiscPanel.choose(for: item.name, changing: item.disc != nil) { file in
                        Task { await model.insertDisc(file, into: item) }
                    }
                }
                .accessibilityIdentifier("library.disc.insert")
                Button("Eject") { Task { await model.ejectDisc(of: item) } }
                    .disabled(item.disc == nil)
                    .accessibilityIdentifier("library.disc.eject")
            }
            .disabled(block != nil)
            .help(block.map(DiscPanel.reason) ?? "")
        }
        .dropDestination(for: URL.self, isEnabled: block == nil) { urls, _ in
            guard let file = urls.first(where: { $0.isFileURL && DiscPanel.isDisc($0) }) else { return }
            Task { await model.insertDisc(file, into: item) }
        }
        .dropConfiguration { _ in .oneFile }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.disc")
    }
}

// The library's Open panel for a disc, as the machine window's: an alias is the file it is, which the library refuses
// before sending (ADR-0152).
@MainActor
enum DiscPanel {
    static let types = [ChosenFiles.iso, UTType(filenameExtension: "cdr")].compactMap(\.self)

    static func choose(for machine: String, changing: Bool, _ chosen: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = types
        panel.message = String(localized: "Choose an ISO or CDR image for the DVD drive of \(machine).")
        panel.prompt = changing ? String(localized: "Change") : String(localized: "Insert")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen(url)
    }

    static func isDisc(_ url: URL) -> Bool {
        ["iso", "cdr"].contains(url.pathExtension.lowercased())
    }

    static func reason(_ block: LibraryEntry.DiscBlock) -> String {
        switch block {
        case .suspended: String(localized: "Its saved memory holds the drive: start it, or discard its memory.")
        case .paused: String(localized: "Resume it to change its disc.")
        case .starting: String(localized: "It is starting.")
        case .stopping: String(localized: "It is stopping.")
        case .creating: String(localized: "It is being created.")
        case .changing: String(localized: "Its disc is changing.")
        }
    }
}
