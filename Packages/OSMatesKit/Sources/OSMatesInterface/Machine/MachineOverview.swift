import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What a library machine is doing now and how to reach it, each section shown only with content; its buttons are the
// engine's overview placement (ADR-0155 point 8). The facts that rarely change are the Info inspector's.
public struct MachineOverview: View {
    private let facts: MachineOverviewFacts

    public init(_ facts: MachineOverviewFacts) {
        self.facts = facts
    }

    public var body: some View {
        Form {
            if facts.entry.hasDisplay {
                Section {
                    MachinePreview(entry: facts.entry, thumbnail: facts.thumbnail)
                }
            }
            OverviewStatus(facts: facts)
            OverviewAgent(facts: facts)
            OverviewConnect(facts: facts)
            OverviewUsage(facts: facts)
            OverviewStorage(facts: facts)
            OverviewDiscs(facts: facts)
        }
        .formStyle(.grouped)
    }
}

extension MachineOverviewFacts {
    // The engine's overview placement, in its order: an action it hides while off is left out, and so is one the app
    // cannot offer, as Open in VS Code without VS Code.
    @MainActor
    func items(
        _ actions: Set<MachineAction>, offers: @MainActor (MachineAction, LibraryEntry) -> Bool
    ) -> [MachineActions.Item] {
        self.actions.items(in: .overview).joined().filter { actions.contains($0.action) && offers($0.action, entry) }
    }
}

struct OverviewStatus: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        Section(String(localized: "Status", bundle: .module)) {
            MachineStatusLabel(entry.status, system: entry.system)
                .accessibilityLabel(Text("Status", bundle: .module))
                .accessibilityValue(Text(verbatim: LibraryWords.accessibilityStatus(of: entry)))
                .accessibilityIdentifier("overview.status")
            if let detail = pauseDetail {
                Text(verbatim: detail)
            }
            if let failure = facts.failure {
                ExplanationView(failure, needsFile: entry.needsInstallationFile) { overview.recover($0) }
                    .disabled(!handlers.isAvailable)
                    .accessibilityIdentifier("overview.failure")
            } else if let detail = facts.failureDetail {
                Label {
                    Text(verbatim: detail)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: ExplanationView.symbolName(of: .failed))
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("overview.failure")
            }
            if let wait = entry.startWait {
                Label {
                    Text(verbatim: wait.description)
                } icon: {
                    Image(systemName: "clock")
                }
                ForEach(facts.items([.cancelStart], offers: handlers.offers)) { item in
                    MachineActionButton(item: item, entry: entry)
                }
            }
            // A template's own actions, which no other section offers (ADR-0161).
            if entry.isTemplate {
                if let words = OverviewWords.origin(entry) {
                    Label {
                        Text(verbatim: words)
                    } icon: {
                        Image(systemName: MachineAction.makeTemplate.symbolName)
                    }
                    .accessibilityIdentifier("overview.template")
                }
                ForEach(facts.items([.newFromTemplate, .removeTemplate], offers: handlers.offers)) { item in
                    MachineActionButton(item: item, entry: entry)
                }
            }
            if case .suspended(let suspension?, _) = entry.state {
                ValueRow(Formats.precise(suspension.savedAt)) { Text("Saved", bundle: .module) }
                ValueRow(Formats.size(suspension.bytes)) { Text("Saved Memory", bundle: .module) }
                if entry.canStart, facts.failure?.actions.contains(.startFromDisk(machine: entry.name)) != true {
                    Button(RecoveryAction.startFromDisk(machine: entry.name).title()) {
                        overview.recover(.startFromDisk(machine: entry.name))
                    }
                    .disabled(!handlers.isAvailable)
                    .help(String(localized: "Discard its saved memory and start it from its disk", bundle: .module))
                    .accessibilityIdentifier("overview.startFromDisk")
                }
            }
            if let network = entry.shownNetwork {
                Label {
                    VStack(alignment: .leading) {
                        Text(verbatim: MachineStatus.Overlay.network(network).title)
                        if network.warns, !Self.isNamed(network) {
                            Text(verbatim: network.description)
                        }
                    }
                } icon: {
                    Image(systemName: "network.slash")
                }
                .accessibilityIdentifier("overview.network")
            }
            if let reason = facts.keptReason {
                Label {
                    VStack(alignment: .leading) {
                        Text(verbatim: OverviewWords.kept(because: reason))
                        Text(verbatim: OverviewWords.keptDetail)
                    }
                } icon: {
                    Image(systemName: "tray.full")
                }
                .accessibilityIdentifier("overview.kept")
            }
            if facts.infoIsStale {
                LabeledContent {
                    Button(String(localized: "Try Again", bundle: .module)) { overview.refreshInfo() }
                        .disabled(!handlers.isAvailable)
                        .accessibilityIdentifier("overview.tryAgain")
                } label: {
                    Label {
                        Text("Some details may be out of date", bundle: .module)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
                .accessibilityIdentifier("overview.outOfDate")
            }
        }
    }

    // What holds a paused machine and what it waits for; a pause of the person's needs no words.
    private var pauseDetail: String? {
        guard case .paused(let detail) = facts.entry.state, facts.entry.pauseReason != .person else { return nil }
        return MachineStatus.pausedDetail(facts.entry.pauseReason) ?? detail
    }

    // The words of these say all there is.
    private static func isNamed(_ network: GuestNetwork) -> Bool {
        switch network {
        case .off, .detached, .restricted: true
        default: false
        }
    }
}

// The agent that uses the machine, the person's way to take it and give it back, and the way back from its session,
// which stays after the session ends (ADR-0077 points 9 and 10, ADR-0085).
struct OverviewAgent: View {
    @Environment(\.libraryHandlers) private var handlers
    let facts: MachineOverviewFacts

    var body: some View {
        let lease = facts.info?.control
        let snapshot = facts.info?.sessionSnapshot
        if lease != nil || snapshot != nil {
            Section(String(localized: "Agent", bundle: .module)) {
                if let lease {
                    let words = OverviewWords.agent(lease)
                    LabeledContent {
                        if isRecorded {
                            Label {
                                Text("Recorded", bundle: .module)
                            } icon: {
                                Image(systemName: "record.circle")
                            }
                            .foregroundStyle(.primary)
                        }
                    } label: {
                        Text(verbatim: words.title)
                        Text(verbatim: words.detail)
                            .foregroundStyle(.primary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("overview.agent")
                } else if let snapshot {
                    Text(verbatim: OverviewWords.session(of: snapshot))
                        .accessibilityIdentifier("overview.agent")
                }
                ButtonRow {
                    ForEach(facts.items(Self.actions, offers: handlers.offers)) { item in
                        MachineActionButton(item: item, entry: facts.entry)
                    }
                }
            }
        }
    }

    private static let actions: Set<MachineAction> = [
        .takeControl, .resumeAgent, .endAgentSession, .undoAgentSession, .showActivity,
    ]

    // A machine that records agents' sessions says so while one uses it (ADR-0101).
    private var isRecorded: Bool {
        switch facts.entry.configuration?.recording {
        case .on?, .video?, .trajectory?: true
        case .off?, nil: false
        }
    }
}

// The guest's CPU, the Mac's and the power it draws for an engine machine (ADR-0076), and the memory the machine takes
// on the Mac against its budget (ADR-0149), while it runs or is paused.
struct OverviewUsage: View {
    let facts: MachineOverviewFacts

    var body: some View {
        let activity = facts.entry.state == .running ? facts.info?.activity : nil
        let memory = runsOrIsPaused ? facts.info?.memory : nil
        if activity != nil || memory != nil {
            Section(String(localized: "Usage", bundle: .module)) {
                if let activity {
                    ValueRow(
                        activity.guestBusy.map { Formats.percent($0) }
                            ?? String(localized: "Needs macOS 27 or later", bundle: .module)
                    ) { Text("Guest CPU", bundle: .module) }
                    .help(
                        String(
                            localized:
                                "Share of the machine’s CPU time it did not spend waiting, over the last 5 seconds.",
                            bundle: .module))
                    ValueRow(Formats.percent(activity.macCPU)) { Text("Mac CPU", bundle: .module) }
                        .help(
                            String(
                                localized:
                                    "CPU time this machine takes on the Mac, as Activity Monitor counts it: a whole core is 100 percent.",
                                bundle: .module))
                    if let watts = activity.watts {
                        ValueRow(Formats.power(watts), identifier: "overview.power") {
                            Text("Power", bundle: .module)
                        }
                        .help(
                            String(
                                localized:
                                    "Power the machine’s process draws on the Mac.",
                                bundle: .module))
                    }
                }
                if let memory {
                    MemoryRows(memory: memory)
                }
            }
        }
    }

    private var runsOrIsPaused: Bool {
        switch facts.entry.state {
        case .running, .paused: true
        default: false
        }
    }
}

// Over the budget, Shut Down gives the memory back (ADR-0149).
private struct MemoryRows: View {
    let memory: MachineMemory

    var body: some View {
        let used = String(
            localized: "\(MachineMemory.spoken(memory.footprint)) of \(MachineMemory.spoken(memory.budget.bytes))",
            bundle: .module)
        switch memory.budget.engine {
        case .hypervisor:
            ValueRow(used) { Text("Memory in Use", bundle: .module) }
                .help(
                    String(
                        localized:
                            "The machine’s memory and what OSMates needs beside it, as Activity Monitor counts them.",
                        bundle: .module))
        case .virtualization:
            ValueRow(used) { Text("OSMates’ Process", bundle: .module) }
                .help(
                    String(
                        localized:
                            "Apple Virtualization holds the machine’s memory in a process of its own, which Activity Monitor lists by the machine’s name.",
                        bundle: .module))
        }
        if memory.isOverBudget {
            Label {
                Text("It passed its budget. Shut it down and start it again to give the memory back.", bundle: .module)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
            .accessibilityIdentifier("overview.memory.over")
        }
    }
}

// What the machine takes on this Mac, in every state, and the compaction osmatesd offers for a fragmented disk while
// the machine is off; a move, an export and a compaction each show their progress with Cancel in one kind of row
// (ADR-0053, ADR-0124, ADR-0147 point 8, ADR-0159).
struct OverviewStorage: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        if let configuration = entry.configuration {
            Section(String(localized: "Storage", bundle: .module)) {
                if let volume = entry.volume {
                    ValueRow(volume, identifier: "overview.volume") { Text("Volume", bundle: .module) }
                }
                if entry.isOffline {
                    Label {
                        Text(verbatim: OverviewWords.offline(entry.volume))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .accessibilityIdentifier("overview.offline")
                }
                ValueRow(
                    OverviewWords.disk(size: configuration.diskSize, allocated: facts.info?.disk?.allocated),
                    identifier: "overview.disk"
                ) { Text("Disk", bundle: .module) }
                if let space = facts.info?.space {
                    ValueRow(Formats.fileSize(space.bundle.allocated)) { Text("Total on This Mac", bundle: .module) }
                        .help(
                            String(
                                localized:
                                    "The machine’s disk, snapshots, saved memory and firmware. Blocks a snapshot shares with the disk count in both; the Snapshots view says what deleting one frees.",
                                bundle: .module))
                }
                if let snapshots = facts.info?.snapshots, !snapshots.isEmpty {
                    LabeledContent {
                        if let space = facts.info?.space {
                            Text(verbatim: Formats.fileSize(space.snapshotsTotal.allocated))
                                .foregroundStyle(.primary)
                        }
                    } label: {
                        Text("Snapshots", bundle: .module)
                        Text(verbatim: OverviewWords.snapshots(snapshots.count))
                            .foregroundStyle(.primary)
                    }
                }
                if let move = entry.move {
                    JobProgressRow(
                        title: Text("Moving to Another Volume", bundle: .module), fraction: move.fraction,
                        message: move.message,
                        cancelHelp: String(localized: "Stop moving; the machine stays where it is", bundle: .module),
                        identifier: "overview.move"
                    ) { overview.cancelMove(entry) }
                }
                if let export = entry.export {
                    JobProgressRow(
                        title: Text("Exporting the Disk", bundle: .module), fraction: export.fraction,
                        message: export.message,
                        cancelHelp: String(
                            localized: "Stop exporting; a file the export made is removed", bundle: .module),
                        identifier: "overview.export"
                    ) { overview.cancelExport(entry) }
                }
                if let compaction = entry.compaction {
                    JobProgressRow(
                        title: Text("Compacting the Disk", bundle: .module), fraction: compaction.fraction,
                        cancelHelp: String(localized: "Stop compacting; the disk stays as it was", bundle: .module),
                        identifier: "overview.compaction"
                    ) { overview.cancelCompaction(entry) }
                } else if facts.info?.disk?.isFragmented == true {
                    Label {
                        VStack(alignment: .leading) {
                            Text(
                                "Its disk is in many pieces, so snapshots and clones pause it longer.", bundle: .module)
                            if !entry.condition.phase.isOff {
                                Text("Shut it down to compact the disk.", bundle: .module)
                            }
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .accessibilityIdentifier("overview.fragmented")
                    ForEach(facts.items([.compactDisk], offers: handlers.offers)) { item in
                        MachineActionButton(item: item, entry: entry)
                    }
                }
            }
        }
    }
}

// A job osmatesd runs on the machine's files: its progress, osmatesd's words for its step when it gives them, and
// Cancel.
struct JobProgressRow: View {
    @Environment(\.libraryHandlers) private var handlers
    let title: Text
    let fraction: Double
    var message = ""
    let cancelHelp: String
    let identifier: String
    let cancel: @MainActor () -> Void

    var body: some View {
        LabeledContent {
            Button(String(localized: "Cancel", bundle: .module), action: cancel)
                .disabled(!handlers.isAvailable)
                .help(cancelHelp)
                .accessibilityIdentifier("\(identifier).cancel")
        } label: {
            ProgressView(value: fraction) {
                title
            } currentValueLabel: {
                Text(verbatim: message.isEmpty ? Formats.percent(fraction) : message)
            }
        }
        .accessibilityIdentifier(identifier)
    }
}

// The disc in the machine's DVD drive, while it runs or is shut down; an ISO or CDR file dropped on it goes in, before
// the library's own drop, which would open a creator (ADR-0122, ADR-0152).
struct OverviewDiscs: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        if entry.isInLibrary, !entry.isCreation {
            Section(String(localized: "Discs", bundle: .module)) {
                ValueRow(
                    entry.disc.map(DiscFile.name(of:)) ?? String(localized: "None", bundle: .module),
                    identifier: "overview.disc.name"
                ) { Text("Drive 1", bundle: .module) }
                ButtonRow {
                    ForEach(facts.items([.insertDisc, .ejectDisc], offers: handlers.offers)) { item in
                        MachineActionButton(
                            item: item, entry: entry,
                            title: LibraryWords.title(of: item.action, hasDisc: entry.disc != nil))
                    }
                }
                if let block = facts.discBlock {
                    Text(verbatim: OverviewWords.disc(block))
                        .accessibilityIdentifier("overview.disc.blocked")
                }
            }
            .dropDestination(for: URL.self, isEnabled: facts.discBlock == nil && handlers.isAvailable) { urls, _ in
                overview.tookDrop(urls, "overview.discs")
                guard let file = urls.first(where: { $0.isFileURL && Self.isDisc($0) }) else { return }
                overview.insertDisc(file, entry)
            }
            .dropConfiguration { _ in .oneFile }
            .accessibilityDropPoint(
                .center, description: Text("Put a disc image in the machine’s drive", bundle: .module)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("overview.discs")
        }
    }

    static func isDisc(_ url: URL) -> Bool {
        ["iso", "cdr"].contains(url.pathExtension.lowercased())
    }
}
