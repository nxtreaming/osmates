import Foundation

// Something that happened to a machine or on its screen, numbered in the order osmatesd learned of it.
public struct VirtualMachineEvent: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: Codable, Hashable, Sendable {
        case state(VirtualMachineState, detail: String?)
        // The agent's version and short build, as GuestAgentIdentity describes it.
        case agentConnected(agent: String)
        // The worker puts the app's build of the agent in place of the guest's (ADR-0040).
        case agentUpdating(from: String, to: String)
        case agentUpdateFailed(reason: String)
        // The guest agent stopped answering while the machine runs.
        case agentLost
        // The agent has not answered for a while and the screen has not changed either.
        case guestUnresponsive
        case loginScreen
        case signedIn(user: String)
        case locked
        case unlocked
        case dialogShown(GuestDialog)
        case dialogClosed(GuestDialog)
        // The display shows a size of the machine's display rule, which the guest or a request chose (ADR-0044), at the
        // scale and, for a Mac display, the density it was asked for (ADR-0048).
        case displayChanged(DisplaySpec)
        // The worker could not open a share's folder, and the guest does not see the share (ADR-0043).
        case shareUnavailable(name: String, reason: String)
        // A machine joined the library, made or cloned; or left it (ADR-0047).
        case created
        case deleted
        // A creation started or was resumed, which `creations()` then lists with its progress.
        case creationStarted
        case creationInterrupted(CreationInterruption)
        // A job compacts the machine's disk, which `library()` lists with the job until it ends (ADR-0053).
        case compactionStarted(job: JobID)
        case compactionEnded
        // A growth's job, and the guest's step at the next start (ADR-0088).
        case diskGrowthStarted(job: JobID)
        case diskGrowthEnded
        // A job moves the machine's bundle to another volume, and where it ended (ADR-0159).
        case moveStarted(job: JobID)
        case moveEnded(to: String?)
        // The person's firmware update of a Windows machine, and the build it put in firmware.fd (ADR-0172).
        case firmwareUpdateStarted(job: JobID)
        case firmwareUpdated(from: String?, to: String, bitLocker: BitLockerStep)
        case firmwareUpdateEnded
        case diskGrown(size: UInt64)
        case partitionGrown(volume: String, size: UInt64, free: UInt64)
        case partitionGrowthWaits(reason: String)
        case partitionGrowthFailed(reason: String, retries: Bool)
        // osmatesd counted the disk image's pieces, off the request path, and `info` has them now (ADR-0053).
        case diskCounted(extents: Int)
        // The engine restarted the machine; for Windows, how many quick restarts in a row this makes (ADR-0060).
        case restarted(inARow: Int?)
        // The machine resumed from a suspension or a snapshot's memory, instead of booting (ADR-0064).
        case resumedFromMemory(RestoredMemory)
        // `vm stop --discard` threw a suspended machine's memory away (ADR-0064).
        case suspensionDiscarded
        // What Windows' screen showed before it restarted, read once the restart was counted or later (ADR-0060).
        case stopCodeShown(WindowsStopCode)
        // Snapshots were taken, edited or deleted; the machine's settings changed; an automatic snapshot could not be
        // taken, or older ones deleted (ADR-0079).
        case snapshotsChanged
        case settingsChanged
        // The machine's name or host name changed, by the person or an agent's session (ADR-0235).
        case renamed(from: String, to: String)
        case hostNameChanged(from: String, to: String)
        case automaticSnapshotFailed(reason: String)
        // The machine's memory was refused, so an automatic snapshot holds its disks only (ADR-0079 point 13).
        case automaticSnapshotWithoutMemory(reason: String)
        case retentionFailed(reason: String)
        // An agent's lease of the machine, by the client's name from its signature (ADR-0077 point 9).
        case controlStarted(holder: String)
        case controlPaused(holder: String)
        case controlResumed(holder: String)
        case controlEnded(holder: String, reason: LeaseEnd)
        // The worker saw the person's input in the window while an agent drove it.
        case personTookControl
        // Nobody sees a run's throwaway clone kept for the person any more: they closed its window, or its lease ended
        // while the window did not show (ADR-0085).
        case keptCloneUnseen
        // The worker's check of the guest's network, and its clock read back, each time it changes (ADR-0078).
        case networkChanged(GuestNetwork)
        case clockChanged(GuestClock)
        // A forward's Mac port cannot be bound or stopped listening; a connection or datagram to it was refused or
        // dropped, at most once a forward in 30 seconds. `forward` is its key, such as 8080 or 15353/udp (ADR-0084).
        case forwardUnavailable(forward: String, reason: String)
        case forwardRefused(forward: String, reason: String)
        // The agent mounted the share device where the guest sees the shares, again when they changed (ADR-0082).
        case sharesMounted(root: String, remounted: Bool)
        // The agent could not mount the shares the worker serves now, for this reason.
        case sharesNotMounted(reason: String)
        // More Mac changes came in a moment than the guest gets one by one: their folders were replayed instead.
        case shareReplayCollapsed(paths: Int)
        // The Mac's changes no longer reach the guest's watchers, for this reason.
        case shareReplayOff(reason: String)
        case workspacePushed(folder: String, guestPath: String)
        // A diff of the workspace, at a stop of the machine or asked for (ADR-0082 point 11).
        case workspaceDiffTaken(path: String, changes: Int, returnPaths: Int, atStop: Bool)
        // The machine stopped without its diff and stays until `workspace diff` or a delete.
        case workspaceKept(reason: String)
        case workspaceForgotten(reason: String)
        // A Linux guest's kernel panicked, oopsed or saw a disk error, as its console says (ADR-0073). The end of a
        // panic is never recorded: the machine's failed state says it.
        case guestKernelFault(GuestKernelFault)
        // The machine's microphone settled in another state; the Mac's sound could not start (ADR-0099).
        case microphone(MicrophoneState)
        case soundUnavailable(reason: String)
        // The machine's camera settled in another state (ADR-0198).
        case camera(CameraState)
        // The worker's answer to whether it can save the machine now changed, or it rejoined (ADR-0111).
        case suspendable(Bool)
        // osmatesd left the machine out of the person's login, or it did not run after a second try (ADR-0123).
        case notStartedAtLogin(Explanation)
        // osmatesd did not start the machine its creation asked it to start once ready, and why (ADR-0233).
        case notStartedWhenReady(Explanation)
        // Windows shows its basic display on the firmware framebuffer while its agent answers, and the virtio GPU
        // again after it (ADR-0114).
        case displayFellBack(reason: String)
        case displayRecovered
        // A Linux guest's 3D driver took no BLOB_ALIGNMENT, or took it again, so the engine maps the guest's addresses
        // in 4 KiB pages, or the Mac's 16 KiB, from the machine's next start (ADR-0193 point 7).
        case gpuPages(fourKiB: Bool)
        // The worker installs the app's Windows driver set, by its name, after the snapshot named; its results; or why
        // it did not, and whether the next cold start tries again (ADR-0114).
        case windowsDriversInstalling(set: String, snapshot: String)
        case windowsDriversInstalled(WindowsDriverReport)
        case windowsDriversNotInstalled(reason: String, retries: Bool)
        // A run of a machine with Rosetta started without it, and why; the guest registered it, once a run, or did not,
        // once each new reason (ADR-0134).
        case rosettaUnavailable(RosettaAvailability)
        case rosettaRegistered(byGuest: Bool)
        case rosettaNotRegistered(reason: String)
        // A program in the guest took a snapshot, reverted or restarted the machine, or its restart's start failed;
        // and the calls refused in a minute because the switch was off, or past the rate (ADR-0131).
        case guestRequest(action: String, snapshot: String?, outcome: String)
        case guestRequestsRefused(count: Int)
        case guestRequestsLimited(count: Int)
        // The worker's footprint stayed over its budget, or came back within it (ADR-0149).
        case memoryOverBudget(MachineMemory)
        case memoryWithinBudget(MachineMemory)
        // A flow or name the machine's filter refused, coalesced, and a change of its policy (ADR-0086).
        case egressBlocked(EgressBlock)
        case egressChanged(EgressChange)
        // A disc went in a drive, from 1, came out, by whom, or could not be opened at a start, a resume or a revert,
        // which left its drive empty (ADR-0152).
        case discInserted(drive: Int, name: String)
        case discEjected(drive: Int, name: String, by: DiscEjection)
        case discUnavailable(drive: Int, name: String, reason: String)
        // A USB device went into the machine, `again` when the machine remembered it and took it back by itself; one
        // left it, and why; one the machine remembers came back but did not go in, for this reason (ADR-0191).
        case usbAttached(device: String, again: Bool)
        case usbDetached(device: String, reason: USBDetachReason)
        case usbNotAttached(device: String, reason: String)
        // An agent sandbox's guest turned off its idle display and lock timers, the machine's or the screen saver of the
        // account named; or a command for that failed, which the agent's next connection tries again (ADR-0082 point 12).
        case screenKeptOn(account: String?)
        case screenNotKeptOn(reason: String)
        // The watchdog restarts it, the restart's number in the hour (ADR-0158).
        case watchdogRestarting(count: Int)
        // The watchdog's restart or stop was refused, as during an update, once a silence; it tries again.
        case watchdogRefused(Explanation)
        // The watchdog left it stopped, the fourth time in an hour or after a start that failed.
        case watchdogLeftStopped(Explanation)
        // osmatesd's own, never a worker's (ADR-0160).
        case credential(CredentialEvent)
        // The guest agent reported another macOS than the one recorded, and the newest snapshot saved before an
        // update from the old one, if any (ADR-0133).
        case macOSChanged(from: MacOSVersion, to: MacOSVersion, wayBack: SnapshotReference?)
        // The watch could not save the machine while Software Update offered it `offered`, nil for an update without a
        // version, and tries again in 30 minutes (ADR-0133).
        case macOSUpdateNotSaved(offered: MacOSVersion?, reason: String)
        // The guest's agent says macOS can use less than half of the machine's memory, once a connection (ADR-0177).
        case macOSMemoryShort(MacOSMemoryShortfall)
        // Return paths of the machine's writable shares that programs in it added, changed or removed, found at its
        // stop or an agent session's end; a share osmatesd could not read for them (ADR-0168).
        case returnPathsChanged(ReturnPathReport)
        case returnPathsUnwatched(share: String, reason: String)
    }

    public var sequence: UInt64
    public var machine: VirtualMachineID
    public var name: String
    public var date: Date
    public var kind: Kind

    public init(sequence: UInt64, machine: VirtualMachineID, name: String, date: Date = .now, kind: Kind) {
        self.sequence = sequence
        self.machine = machine
        self.name = name
        self.date = date
        self.kind = kind
    }

    public var id: UInt64 { sequence }
}

extension VirtualMachineEvent.Kind: CustomStringConvertible, HostTextConvertible {
    // "8080 (tcp)" for the key 8080.
    private static func spoken(_ forward: String) -> String {
        guard let key = try? PortForward.Key(parsing: forward) else { return forward }
        return "\(key.hostPort) (\(key.transport.rawValue))"
    }

    // The sentences that quote the guest keep its words as guest pieces (ADR-0102).
    public var text: HostText {
        switch self {
        case .agentConnected(let agent): "guest agent \(guest: agent) connected"
        case .agentUpdating(let from, let to): "updating the guest agent from \(guest: from) to \(host: to)"
        case .agentUpdateFailed(let reason): "the guest agent could not be updated: \(guest: reason)"
        case .signedIn(let user): "\(guest: user) is signed in"
        case .partitionGrown(let volume, let size, let free):
            "the guest's \(guest: volume) grew to \(host: DiskGrowth.spoken(size)), \(host: DiskGrowth.spoken(free)) free"
        case .partitionGrowthWaits(let reason):
            "the guest's system volume did not grow yet: \(guest: reason); it tries again at the next start"
        case .partitionGrowthFailed(let reason, let retries):
            "the guest's system volume did not grow: \(guest: reason)"
                + (retries ? "; it tries again at the next start" : "")
        case .clockChanged(let clock): "the guest's clock was \(clock)"
        case .forwardRefused(let forward, let reason):
            "a connection to Mac port \(host: Self.spoken(forward)) was refused: \(guest: reason)"
        case .sharesMounted(let root, let remounted):
            "the guest \(host: remounted ? "mounted its shares again" : "mounted its shares") at \(guest: root)"
        case .sharesNotMounted(let reason): "the guest could not mount its shares: \(guest: reason)"
        case .shareReplayOff(let reason): "the Mac's changes no longer reach the guest's watchers: \(guest: reason)"
        case .workspaceKept(let reason):
            "kept with its workspace's diff not taken, until its diff is taken or it is deleted: \(guest: reason)"
        case .workspaceForgotten(let reason): "its workspace was forgotten: \(guest: reason)"
        case .stopCodeShown(let code): "Windows' screen showed \(code) before it restarted"
        case .guestKernelFault(let fault): fault.text
        case .notStartedAtLogin(let explanation): "not started at login: \(explanation)"
        case .notStartedWhenReady(let explanation): "not started once created: \(explanation)"
        case .watchdogLeftStopped(let explanation): "its watchdog left it stopped: \(explanation)"
        case .watchdogRefused(let explanation):
            "its guest agent did not answer for 3 minutes; its watchdog could not act and tries again in 3 minutes: "
                + "\(explanation)"
        case .windowsDriversInstalled(let report): Self.text(of: report)
        case .windowsDriversNotInstalled(let reason, let retries):
            "Windows drivers not installed: \(guest: reason)" + (retries ? "; the next cold start tries again" : "")
        case .rosettaNotRegistered(let reason): "the guest did not set up Rosetta: \(guest: reason)"
        case .screenKeptOn(let account?): "\(guest: account)'s screen saver does not start while the guest is idle"
        case .screenNotKeptOn(let reason):
            "the guest did not keep its screen on while idle: \(guest: reason); its agent's next connection tries again"
        case .guestRequest(let action, let snapshot?, let outcome):
            "a program in the guest asked to \(host: action) \(guest: snapshot): \(host: outcome)"
        case .egressBlocked(let block): block.text
        case .returnPathsChanged(let report): Self.text(of: report)
        default: HostText(host: description)
        }
    }

    // The paths are the guest's names.
    private static func text(of report: ReturnPathReport) -> HostText {
        let count = report.count
        var text: HostText =
            "programs in the guest changed \(host: "\(count) file\(count == 1 ? "" : "s")") of its writable shares that "
            + "the Mac can run, found at \(host: report.moment == .stop ? "its stop" : "an agent session's end"): "
        for (index, change) in report.changes.enumerated() {
            if index > 0 { text += ", " }
            text += "\(host: change.share)/\(guest: change.path) (\(host: change.kind.rawValue))"
        }
        if report.more > 0 {
            text += " and \(host: String(report.more)) more"
        }
        return text
    }

    // A failed tool's output is the guest's words.
    private static func text(of report: WindowsDriverReport) -> HostText {
        var text: HostText = "Windows drivers \(host: report.name): "
        for (index, result) in report.results.enumerated() {
            if index > 0 { text += ", " }
            text += HostText(host: result.spoken)
            if let output = result.output, !output.isEmpty {
                text += " (\(guest: output))"
            }
        }
        if report.displayDidNotStart {
            text +=
                ". Windows shows its basic display: the display driver did not start. Snapshot "
                + "\"\(host: report.snapshotName)\" undoes the change."
        }
        return text
    }

    public var description: String {
        switch self {
        case .state(let state, let detail): detail.map { "\(state.rawValue): \($0)" } ?? state.rawValue
        case .agentConnected, .agentUpdating, .agentUpdateFailed, .signedIn, .partitionGrown, .partitionGrowthWaits,
            .partitionGrowthFailed, .clockChanged, .forwardRefused, .sharesMounted, .sharesNotMounted, .shareReplayOff,
            .workspaceKept, .workspaceForgotten, .stopCodeShown, .guestKernelFault, .notStartedAtLogin,
            .notStartedWhenReady,
            .watchdogLeftStopped, .watchdogRefused, .windowsDriversInstalled, .windowsDriversNotInstalled,
            .rosettaNotRegistered, .screenNotKeptOn, .screenKeptOn(account: .some), .returnPathsChanged:
            text.description
        case .screenKeptOn(account: nil): "the guest's display stays on and its screen unlocked while idle"
        case .guestRequest(let action, let snapshot, let outcome):
            snapshot.map { _ in text.description } ?? "a program in the guest asked to \(action): \(outcome)"
        case .guestRequestsRefused(let count):
            "\(count) request\(count == 1 ? "" : "s") of programs in the guest refused: they may not ask"
        case .guestRequestsLimited(let count):
            "\(count) request\(count == 1 ? "" : "s") of programs in the guest refused: more than 10 a minute"
        case .memoryOverBudget(let memory), .memoryWithinBudget(let memory): memory.eventText
        case .agentLost: "the guest agent stopped answering"
        case .watchdogRestarting(let count):
            "its guest agent did not answer for 3 minutes, so its watchdog restarts it: restart \(count) of "
                + "\(Watchdog.restartsPerHour) in an hour"
        case .guestUnresponsive: "the guest is not responding"
        case .loginScreen: "the login screen shows"
        case .locked: "the screen is locked"
        case .unlocked: "the screen is unlocked"
        case .dialogShown(let dialog): "a system prompt shows: \(dialog.rawValue)"
        case .dialogClosed(let dialog): "the system prompt closed: \(dialog.rawValue)"
        case .displayChanged(let display):
            "the display shows \(display.width) x \(display.height)"
                + (display.scale == 1 ? "" : " at scale \(display.scale)")
        case .shareUnavailable(let name, let reason): "the guest does not see share \(name): \(reason)"
        case .created: "created"
        case .deleted: "deleted"
        case .creationStarted: "creating"
        case .creationInterrupted(let interruption): "creation interrupted: \(interruption)"
        case .compactionStarted(let job): "compacting its disk (job \(job))"
        case .compactionEnded: "no longer compacting its disk"
        case .diskCounted(let extents): "its disk image is in \(extents) pieces"
        case .diskGrowthStarted(let job): "growing its disk (job \(job))"
        case .diskGrowthEnded: "no longer growing its disk"
        case .moveStarted(let job): "moving to another volume (job \(job))"
        case .moveEnded(let volume?): "moved to \(volume)"
        case .moveEnded(nil): "no longer moving"
        case .diskGrown(let size): "its disk grew to \(DiskGrowth.spoken(size))"
        case .firmwareUpdateStarted(let job): "updating its firmware (job \(job))"
        case .firmwareUpdated(let from, let to, let bitLocker):
            "its firmware went from \(from.map { "EDK2 \($0)" } ?? "an unrecorded build") to EDK2 \(to); "
                + bitLocker.spoken
        case .firmwareUpdateEnded: "no longer updating its firmware"
        case .restarted(let inARow?) where inARow > 0:
            "the guest restarted (\(inARow) quick restart\(inARow == 1 ? "" : "s") in a row)"
        case .restarted: "the guest restarted"
        case .resumedFromMemory(let restored): restored.description
        case .suspensionDiscarded: "its saved memory was discarded"
        case .snapshotsChanged: "its snapshots changed"
        case .settingsChanged: "its settings changed"
        case .renamed(let from, let to): "renamed from \"\(from)\" to \"\(to)\""
        case .hostNameChanged(let from, let to): "its host name went from \(from) to \(to)"
        case .automaticSnapshotFailed(let reason): "an automatic snapshot could not be taken: \(reason)"
        case .automaticSnapshotWithoutMemory(let reason):
            "an automatic snapshot holds the disks only, because \(reason)"
        case .retentionFailed(let reason): "older automatic snapshots could not be deleted: \(reason)"
        case .controlStarted(let holder): "\(holder) is driving it"
        case .controlPaused(let holder): "\(holder) is paused; the person has it"
        case .controlResumed(let holder): "\(holder) drives it again"
        case .controlEnded(let holder, let reason): "\(holder) no longer drives it: \(reason.description)"
        case .personTookControl: "the person used its window"
        case .keptCloneUnseen: "nobody sees this clone kept for the person"
        case .networkChanged(let network): "the guest's network: \(network)"
        case .forwardUnavailable(let forward, let reason):
            "Mac port \(Self.spoken(forward)) is not forwarded: \(reason)"
        case .shareReplayCollapsed(let paths): "\(paths) changes on the Mac reached the guest as their folders"
        case .workspacePushed(let folder, let guestPath): "\(folder) was copied in as the workspace at \(guestPath)"
        case .workspaceDiffTaken(let path, let changes, let returnPaths, let atStop):
            "the workspace's diff\(atStop ? ", taken at the stop," : "") is at \(path): \(changes) "
                + "change\(changes == 1 ? "" : "s"), \(returnPaths) return path\(returnPaths == 1 ? "" : "s")"
        case .microphone(let state): "the microphone is \(state.spoken)"
        case .soundUnavailable(let reason): "the Mac's sound is unavailable: \(reason)"
        case .camera(let state): "the camera is \(state.spoken)"
        case .suspendable(let can): can ? "the machine can be suspended now" : "the machine cannot be suspended now"
        case .displayFellBack(let reason): "the display fell back to the firmware framebuffer: \(reason)"
        case .displayRecovered: "the display shows the virtio GPU again"
        case .gpuPages(fourKiB: true):
            "its 3D driver places the GPU's memory on 4 KiB pages, which the machine gets from its next start, and "
                + "Vulkan on the Mac's GPU with them"
        case .gpuPages(fourKiB: false):
            "its 3D driver keeps to the Mac's 16 KiB pages, which the machine gets again from its next start"
        case .windowsDriversInstalling(let set, let snapshot):
            "installing Windows drivers \(set) after snapshot \"\(snapshot)\""
        case .rosettaUnavailable(let availability):
            "started without Rosetta" + (availability.reason.map { ": \($0)" } ?? "")
        case .rosettaRegistered(let byGuest):
            byGuest
                ? "the guest runs x86_64 Linux programs through its own entry for Rosetta"
                : "the guest runs x86_64 Linux programs through Rosetta"
        case .egressBlocked(let block): block.description
        case .egressChanged(let change): change.description
        case .discInserted(let drive, let name): "\(name) is in disc drive \(drive)"
        case .discEjected(let drive, let name, .person): "\(name) was ejected from disc drive \(drive)"
        case .discEjected(let drive, let name, .guest): "the guest ejected \(name) from disc drive \(drive)"
        case .discEjected(let drive, let name, .forced):
            "\(name) was ejected from disc drive \(drive) though the guest held it"
        case .discUnavailable(let drive, let name, let reason):
            "disc drive \(drive) is empty: \(name) could not be opened, as \(reason)"
        case .usbAttached(let device, false): "\(device) is attached"
        case .usbAttached(let device, true): "\(device) came back and is attached again"
        case .usbDetached(let device, .asked): "\(device) was detached"
        case .usbDetached(let device, .unplugged): "\(device) left: it was unplugged or taken back by macOS"
        case .usbDetached(let device, .policy):
            "\(device) was detached: the machine's network access is limited, and it has a network adapter's class"
        case .usbNotAttached(let device, let reason): "\(device) came back but was not attached: \(reason)"
        case .credential(let event): event.description
        case .macOSChanged(let from, let to, let wayBack?):
            "macOS went from \(from) to \(to); to go back, revert to \"\(wayBack.name)\" (\(wayBack.id.uuidString))"
        case .macOSChanged(let from, let to, nil):
            "macOS went from \(from) to \(to); no snapshot was saved before it"
        case .macOSUpdateNotSaved(let offered, let reason):
            "the snapshot before \(offered.map { "macOS \($0)" } ?? "a macOS update") could not be taken: \(reason)"
        case .macOSMemoryShort(let memory):
            "macOS can use only \(MacOSMemoryShortfall.spoken(memory.usable)) of its "
                + "\(MacOSMemoryShortfall.spoken(memory.configured)) of memory, Apple's bug after a macOS update inside "
                + "the machine: revert to a snapshot from before the update, or make a new machine from a restore image "
                + "(IPSW)"
        case .returnPathsUnwatched(let share, let reason):
            "the files of share \(share) that the Mac can run are not watched: \(reason)"
        }
    }
}

// A snapshot by its identifier and the name it had, which automatic snapshots may share (ADR-0079).
public struct SnapshotReference: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    public init(_ snapshot: SnapshotRecord) {
        self.init(id: snapshot.id, name: snapshot.name)
    }
}

// What osmatesd and the machine's guest agent know about a machine now.
public struct MachineInfo: Codable, Hashable, Sendable {
    public var status: VirtualMachineStatus
    // Nil for a machine started from a spec file rather than the library.
    public var configuration: MachineDetails?
    public var display: DisplayState?
    // A running machine's displays, each port's connection and place on the guest's desktop, where it has ports
    // (ADR-0226).
    public var displays: MachineDisplays?
    public var agent: GuestAgentStatus?
    public var snapshots: [SnapshotRecord]
    // The worker's while the machine runs; the stored setting while it is stopped.
    public var clipboard: ClipboardStatus?
    // What the worker serves while the machine runs; the configuration has them while it is stopped.
    public var shares: [ShareStatus]?
    // The writable shares whose folder holds a git repository, as osmatesd last read it (ADR-0168).
    public var repositoryShares: [String]?
    // A library machine's root disk.
    public var disk: DiskUsage?
    // The disks an import brought, disk 2 and on (ADR-0147 point 7).
    public var dataDisks: [DataDiskUsage]?
    // The job compacting that disk (ADR-0053), or growing it (ADR-0088).
    public var compaction: JobID?
    public var diskGrowth: JobID?
    // What the asking agent's client may do with it; nil for the person (ADR-0077).
    public var access: MachineAccess?
    public var control: MachineLease?
    // An engine machine's, while it runs and is not paused (ADR-0076).
    public var activity: MachineActivity?
    // The worker's while the machine runs; the configuration's, stopped, otherwise (ADR-0084).
    public var forwards: [ForwardStatus]?
    // A Linux machine whose agent never answered, once a wait for it ended or it ran the start timeout without it:
    // CloudInitSeed.neverAnsweredHint says how to install the agent (ADR-0090).
    public var agentNeverAnswered: Bool
    // An engine machine's: the worker's while it runs, its settings while it is stopped (ADR-0099).
    public var sound: SoundStatus?
    // An engine machine's camera: the worker's while it runs, its settings while it is stopped (ADR-0198).
    public var camera: CameraStatus?
    // What a library machine's bundle and snapshots take, only when the description asked (ADR-0124).
    public var space: MachineSpace?
    // Why a running Windows machine shows its basic display: a run without the virtio GPU, or a fall back its worker
    // recorded in this boot (ADR-0114).
    public var basicDisplay: BasicDisplayCause?
    // A run started in macOS Recovery, where the guest agent doesn't run (ADR-0237).
    public var startedInRecovery: Bool?
    // A running machine's pages, which stay until its next start whatever its 3D driver records (ADR-0193 point 7).
    public var fourKiBPagesThisRun: Bool?
    // A Linux machine on Virtualization.framework's, whatever its setting (ADR-0134).
    public var rosetta: RosettaStatus?
    // Whether programs in a library machine may ask for its snapshots, reverts and restarts (ADR-0131).
    public var guestRequests: Bool?
    // The worker's, while the machine runs or is paused (ADR-0149).
    public var memory: MachineMemory?
    // Its policy, and while it runs its network's path and what its filter counted (ADR-0086).
    public var egress: EgressStatus?
    // Its DVD drives: the worker's while the machine runs, the configuration's otherwise (ADR-0152).
    public var discDrives: [DiscDrive]?
    // The volume and the path of a library machine's bundle (ADR-0159).
    public var volume: String?
    public var bundle: String?
    // The job moving it to another volume (ADR-0159).
    public var move: JobID?
    // The job updating a Windows machine's firmware, and the EDK2 build a new machine gets when the image cache's
    // newest differs from the machine's, from a listing of the cache (ADR-0172).
    public var firmwareUpdate: JobID?
    public var firmwareOffered: String?
    // The credentials granted to it, each with its grant here alone; never a value (ADR-0160).
    public var credentials: [CredentialSummary]?
    // A library machine's address on its shared or host-only network, which the network's record fixes (ADR-0148
    // point 8, amended).
    public var fixedAddress: IPv4Address?
    // The interface a library machine's shared network names in its record (ADR-0078, amended 2026-12-08).
    public var networkInterface: String?
    // True while a library machine has more displays than its guest's display driver draws (ADR-0188).
    public var guestDrawsOneDisplay: Bool?
    // Why a library machine shows one display on this Mac, which `vm info` says; nil where it shows more or has no
    // display (ADR-0226).
    public var oneDisplay: OneDisplayReason?
    // True while a library machine has HDR its guest's display driver does not draw (ADR-0206).
    public var guestDrawsNoHighDynamicRange: Bool?
    // What the machine has on its engine and lacks against the other; a spec file's from its spec (ADR-0187).
    public var engine: EngineFacts?
    // What a library machine reaches past its own disks, in one place (ADR-0243).
    public var reach: MachineReach?
    // A running Windows machine's apps in windows of their own, as its worker says (ADR-0249 point 2).
    public var seamless: SeamlessState?

    public init(
        status: VirtualMachineStatus, configuration: MachineConfiguration? = nil, display: DisplayState? = nil,
        agent: GuestAgentStatus? = nil, snapshots: [SnapshotRecord] = [], clipboard: ClipboardStatus? = nil,
        shares: [ShareStatus]? = nil, disk: DiskUsage? = nil, compaction: JobID? = nil, diskGrowth: JobID? = nil,
        access: MachineAccess? = nil, control: MachineLease? = nil, activity: MachineActivity? = nil,
        forwards: [ForwardStatus]? = nil, agentNeverAnswered: Bool = false, sound: SoundStatus? = nil,
        space: MachineSpace? = nil, basicDisplay: BasicDisplayCause? = nil, rosetta: RosettaStatus? = nil,
        dataDisks: [DataDiskUsage]? = nil, memory: MachineMemory? = nil, egress: EgressStatus? = nil,
        discDrives: [DiscDrive]? = nil, volume: String? = nil, bundle: String? = nil, move: JobID? = nil
    ) {
        self.volume = volume
        self.bundle = bundle
        self.move = move
        self.dataDisks = dataDisks
        self.status = status
        self.configuration = configuration.map(MachineDetails.init)
        guestDrawsOneDisplay = configuration?.guestDrawsOneDisplay == true ? true : nil
        oneDisplay = configuration.flatMap { Self.oneDisplay(of: $0, on: .everyFeature) }
        guestDrawsNoHighDynamicRange = configuration?.guestDrawsNoHighDynamicRange == true ? true : nil
        self.display = display
        self.agent = agent
        self.snapshots = snapshots
        self.clipboard = clipboard
        self.shares = shares
        self.disk = disk
        self.compaction = compaction
        self.diskGrowth = diskGrowth
        self.access = access
        self.control = control
        self.activity = activity
        self.forwards = forwards
        self.agentNeverAnswered = agentNeverAnswered
        self.sound = sound
        self.space = space
        self.basicDisplay = basicDisplay
        self.rosetta = rosetta
        self.memory = memory
        self.egress = egress
        self.discDrives = discDrives
        engine = configuration?.engineFacts
    }

    // The latest snapshot of an agent's session, which Undo Agent Session reverts to.
    public var sessionSnapshot: SnapshotRecord? {
        snapshots.last { $0.session != nil }
    }

    public static func oneDisplay(of machine: some ConfiguredMachine, on macOS: HostMacOS) -> OneDisplayReason? {
        machine.displayCountAvailability(on: macOS).reason.flatMap { $0 == .noDisplay ? nil : $0 }
    }
}

public enum BasicDisplayCause: String, Codable, Hashable, Sendable, CaseIterable {
    case startedWithoutGPU
    case fellBack
}

public struct GuestAgentStatus: Codable, Hashable, Sendable {
    public var identity: GuestAgentIdentity?
    public var guest: GuestInfo?
    public var session: GuestSessionState?
    public var update: GuestAgentUpdate?
    // What Windows last said of its display: its mode, and whether it draws at the machine's scale yet.
    public var display: GuestDisplayState?
    // Why the agent did not answer, or is not used; its words are pieces apart (ADR-0102).
    public var problem: HostText?
    // The worker's last check of the guest's network and clock (ADR-0078).
    public var readiness: GuestReadiness?
    // A macOS guest's zone, languages, region and keyboard, read when asked (ADR-0125).
    public var locale: GuestLocaleState?
    // Whether this Mac has the layout the guest's keys go through, which OSMates types on; nil when not asked.
    public var layoutOnThisMac: Bool?
    // What the agent last said of the credential authority in its trust, in this run (ADR-0160 point 7).
    public var trust: GuestTrustState?

    public init(
        identity: GuestAgentIdentity? = nil, guest: GuestInfo? = nil, session: GuestSessionState? = nil,
        update: GuestAgentUpdate? = nil, display: GuestDisplayState? = nil, problem: HostText? = nil,
        readiness: GuestReadiness? = nil, locale: GuestLocaleState? = nil
    ) {
        self.identity = identity
        self.guest = guest
        self.session = session
        self.update = update
        self.display = display
        self.problem = problem
        self.readiness = readiness
        self.locale = locale
    }
}

public enum GuestAgentUpdate: Codable, Hashable, Sendable {
    case updating(to: String)
    case failed(reason: String)
}

public enum MachineLogSource: String, Codable, Hashable, Sendable, CaseIterable {
    // What the guest wrote to its serial console.
    case console
    // What the machine's worker logged while it runs.
    case worker
    // The machine's events.
    case events
    // What its filter decided while its network access was limited, by name or identifier (ADR-0086).
    case egress
}

extension VirtualMachineEvent.Kind {
    // The events the audit trail keeps: lifecycle, leases, workspaces and the guest's network (ADR-0098 point 2). Each
    // new kind decides here.
    public var audited: (op: String, detail: [String: AuditValue])? {
        switch self {
        case .state(let state, let detail):
            (
                "state",
                ["state": AuditValue(state.rawValue)].merging(detail.map { ["detail": AuditValue($0)] } ?? [:]) {
                    _, new in new
                }
            )
        case .created: ("created", [:])
        case .deleted: ("deleted", [:])
        case .renamed(let from, let to): ("renamed", ["from": AuditValue(from), "to": AuditValue(to)])
        case .hostNameChanged(let from, let to):
            ("hostNameChanged", ["from": AuditValue(from), "to": AuditValue(to)])
        case .creationStarted: ("creationStarted", [:])
        case .creationInterrupted(let interruption):
            ("creationInterrupted", ["reason": AuditValue(interruption.description)])
        case .restarted(let inARow): ("restarted", inARow.map { ["inARow": AuditValue($0)] } ?? [:])
        case .resumedFromMemory(let memory): ("resumedFromMemory", ["memory": AuditValue(memory.description)])
        case .suspensionDiscarded: ("suspensionDiscarded", [:])
        case .stopCodeShown(let code): ("stopCodeShown", ["code": AuditValue(code.description)])
        case .guestKernelFault(let fault): ("guestKernelFault", ["fault": AuditValue(fault.description)])
        case .microphone(let state): ("microphone", ["state": AuditValue(state.rawValue)])
        case .camera(let state): ("camera", ["state": AuditValue(state.rawValue)])
        case .suspendable(let can): ("suspendable", ["can": AuditValue(can)])
        case .notStartedAtLogin(let explanation):
            ("notStartedAtLogin", ["reason": AuditValue(explanation.description)])
        case .notStartedWhenReady(let explanation):
            ("notStartedWhenReady", ["reason": AuditValue(explanation.description)])
        // A change OSMates makes to the guest, by the set's name and the snapshot that undoes it (ADR-0114).
        case .windowsDriversInstalling(let set, let snapshot):
            ("windowsDriversInstalling", ["set": AuditValue(set), "snapshot": AuditValue(snapshot)])
        case .windowsDriversInstalled(let report):
            (
                "windowsDriversInstalled",
                [
                    "set": AuditValue(report.name), "snapshot": AuditValue(report.snapshotName),
                    "results": AuditValue(report.results.spoken),
                ]
            )
        case .guestRequest(let action, let snapshot, let outcome):
            (
                "guestRequest",
                ["action": AuditValue(action), "outcome": AuditValue(outcome)].merging(
                    snapshot.map { ["snapshot": AuditValue($0)] } ?? [:]
                ) { _, new in new }
            )
        case .guestRequestsRefused(let count): ("guestRequestsRefused", ["count": AuditValue(count)])
        case .guestRequestsLimited(let count): ("guestRequestsLimited", ["count": AuditValue(count)])
        case .egressBlocked(let block):
            (
                "egressBlocked",
                [
                    "destination": AuditValue(block.destination), "reason": AuditValue(block.reason.rawValue),
                    "count": AuditValue(block.count),
                ].merging(block.port.map { ["port": AuditValue(Int($0))] } ?? [:]) { _, new in new }
            )
        case .usbAttached(let device, let again):
            ("usbAttached", ["device": AuditValue(device), "again": AuditValue(again)])
        case .usbDetached(let device, let reason):
            ("usbDetached", ["device": AuditValue(device), "reason": AuditValue(reason.rawValue)])
        case .usbNotAttached(let device, let reason):
            ("usbNotAttached", ["device": AuditValue(device), "reason": AuditValue(reason)])
        case .egressChanged(let change):
            (
                "egressChanged",
                ["mode": AuditValue(change.mode.rawValue), "restartNeeded": AuditValue(change.restartNeeded)].merging(
                    change.path.map { ["path": AuditValue($0.rawValue)] } ?? [:]
                ) { _, new in new }
            )
        case .controlStarted(let holder): ("controlStarted", ["holder": AuditValue(holder)])
        case .controlPaused(let holder): ("controlPaused", ["holder": AuditValue(holder)])
        case .controlResumed(let holder): ("controlResumed", ["holder": AuditValue(holder)])
        case .controlEnded(let holder, let reason):
            ("controlEnded", ["holder": AuditValue(holder), "reason": AuditValue(reason.rawValue)])
        case .personTookControl: ("personTookControl", [:])
        case .keptCloneUnseen: ("keptCloneUnseen", [:])
        case .networkChanged(let network): ("networkChanged", ["network": AuditValue(network.description)])
        case .workspacePushed(let folder, let guestPath):
            ("workspacePushed", ["folder": AuditValue(folder), "guestPath": AuditValue(guestPath)])
        case .workspaceDiffTaken(let path, let changes, let returnPaths, let atStop):
            (
                "workspaceDiffTaken",
                [
                    "path": AuditValue(path), "changes": AuditValue(changes), "returnPaths": AuditValue(returnPaths),
                    "atStop": AuditValue(atStop),
                ]
            )
        case .workspaceKept(let reason): ("workspaceKept", ["reason": AuditValue(reason)])
        case .workspaceForgotten(let reason): ("workspaceForgotten", ["reason": AuditValue(reason)])
        // A change OSMates made below the guest, the build it put in and what BitLocker did (ADR-0172).
        case .firmwareUpdated(let from, let to, let bitLocker):
            (
                "firmwareUpdated",
                ["to": AuditValue(to), "bitLocker": AuditValue(bitLocker.encodedCase.rawValue)].merging(
                    from.map { ["from": AuditValue($0)] } ?? [:]
                ) { _, new in new }
            )
        // A change in the guest OSMates did not make, as an update installed from its own System Settings (ADR-0133).
        case .macOSChanged(let from, let to, let wayBack):
            (
                "macOSChanged",
                ["from": AuditValue(from.description), "to": AuditValue(to.description)].merging(
                    wayBack.map { ["snapshot": AuditValue($0.id.uuidString)] } ?? [:]
                ) { _, new in new }
            )
        case .returnPathsUnwatched(let share, let reason):
            ("returnPathsUnwatched", ["share": AuditValue(share), "reason": AuditValue(reason)])
        case .credential(let event):
            (
                "credential",
                ["credential": AuditValue(event.credential), "change": AuditValue(event.change.rawValue)].merging(
                    event.reason.map { ["reason": AuditValue($0.rawValue)] } ?? [:]
                ) { _, new in new }
            )
        case .agentConnected, .agentUpdating, .agentUpdateFailed, .agentLost, .guestUnresponsive, .loginScreen,
            .signedIn, .locked, .unlocked, .dialogShown, .dialogClosed, .displayChanged, .shareUnavailable,
            .compactionStarted, .compactionEnded, .diskGrowthStarted, .diskGrowthEnded, .moveStarted, .moveEnded,
            .firmwareUpdateStarted, .firmwareUpdateEnded, .diskGrown, .partitionGrown, .partitionGrowthWaits,
            .partitionGrowthFailed, .diskCounted, .snapshotsChanged,
            .settingsChanged,
            .automaticSnapshotFailed, .automaticSnapshotWithoutMemory, .retentionFailed, .clockChanged,
            .forwardUnavailable, .forwardRefused, .sharesMounted, .sharesNotMounted, .shareReplayCollapsed,
            .shareReplayOff, .soundUnavailable, .displayFellBack, .displayRecovered, .windowsDriversNotInstalled,
            .gpuPages, .rosettaUnavailable, .rosettaRegistered, .rosettaNotRegistered, .memoryOverBudget,
            .memoryWithinBudget,
            .discInserted, .discEjected, .discUnavailable, .screenKeptOn, .screenNotKeptOn, .watchdogRestarting,
            .watchdogLeftStopped, .watchdogRefused, .macOSUpdateNotSaved, .macOSMemoryShort, .returnPathsChanged:
            nil
        }
    }

    // The trail's records of the event: one for each of a report's files (ADR-0168), else the one `audited` gives.
    public var auditLines: [(op: String, detail: [String: AuditValue])] {
        if case .returnPathsChanged(let report) = self { return report.auditLines }
        return audited.map { [$0] } ?? []
    }
}

extension GuestAgentUpdate: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case updating, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .updating: .updating
        case .failed: .failed
        }
    }
}

extension VirtualMachineEvent.Kind: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case state, agentConnected, agentUpdating, agentUpdateFailed, agentLost, guestUnresponsive, loginScreen
        case signedIn, locked, unlocked, dialogShown, dialogClosed, displayChanged, shareUnavailable, created, deleted
        case creationStarted, creationInterrupted, compactionStarted, compactionEnded, diskGrowthStarted
        case diskGrowthEnded, diskGrown, partitionGrown, partitionGrowthWaits, partitionGrowthFailed, diskCounted
        case restarted, resumedFromMemory, suspensionDiscarded, stopCodeShown, snapshotsChanged, settingsChanged
        case renamed, hostNameChanged
        case automaticSnapshotFailed, automaticSnapshotWithoutMemory, retentionFailed, controlStarted, controlPaused
        case controlResumed, controlEnded, personTookControl, keptCloneUnseen, networkChanged, clockChanged
        case forwardUnavailable, forwardRefused, sharesMounted, sharesNotMounted, shareReplayCollapsed, shareReplayOff
        case workspacePushed, workspaceDiffTaken, workspaceKept, workspaceForgotten, guestKernelFault, microphone
        case soundUnavailable, suspendable, notStartedAtLogin, notStartedWhenReady, displayFellBack, displayRecovered
        case gpuPages
        case camera
        case windowsDriversInstalling, windowsDriversInstalled, windowsDriversNotInstalled, rosettaUnavailable
        case rosettaRegistered, rosettaNotRegistered, guestRequest, guestRequestsRefused, guestRequestsLimited
        case memoryOverBudget, memoryWithinBudget
        case egressBlocked, egressChanged
        case discInserted, discEjected, discUnavailable
        case usbAttached, usbDetached, usbNotAttached
        case screenKeptOn, screenNotKeptOn
        case watchdogRestarting, watchdogLeftStopped, watchdogRefused
        case moveStarted, moveEnded
        case firmwareUpdateStarted, firmwareUpdated, firmwareUpdateEnded
        case credential
        case macOSChanged, macOSUpdateNotSaved, macOSMemoryShort
        case returnPathsChanged, returnPathsUnwatched
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .state: .state
        case .agentConnected: .agentConnected
        case .agentUpdating: .agentUpdating
        case .agentUpdateFailed: .agentUpdateFailed
        case .agentLost: .agentLost
        case .guestUnresponsive: .guestUnresponsive
        case .loginScreen: .loginScreen
        case .signedIn: .signedIn
        case .locked: .locked
        case .unlocked: .unlocked
        case .dialogShown: .dialogShown
        case .dialogClosed: .dialogClosed
        case .displayChanged: .displayChanged
        case .shareUnavailable: .shareUnavailable
        case .created: .created
        case .deleted: .deleted
        case .creationStarted: .creationStarted
        case .creationInterrupted: .creationInterrupted
        case .compactionStarted: .compactionStarted
        case .compactionEnded: .compactionEnded
        case .diskGrowthStarted: .diskGrowthStarted
        case .diskGrowthEnded: .diskGrowthEnded
        case .moveStarted: .moveStarted
        case .moveEnded: .moveEnded
        case .diskGrown: .diskGrown
        case .partitionGrown: .partitionGrown
        case .partitionGrowthWaits: .partitionGrowthWaits
        case .partitionGrowthFailed: .partitionGrowthFailed
        case .diskCounted: .diskCounted
        case .restarted: .restarted
        case .resumedFromMemory: .resumedFromMemory
        case .suspensionDiscarded: .suspensionDiscarded
        case .stopCodeShown: .stopCodeShown
        case .snapshotsChanged: .snapshotsChanged
        case .settingsChanged: .settingsChanged
        case .renamed: .renamed
        case .hostNameChanged: .hostNameChanged
        case .automaticSnapshotFailed: .automaticSnapshotFailed
        case .automaticSnapshotWithoutMemory: .automaticSnapshotWithoutMemory
        case .retentionFailed: .retentionFailed
        case .controlStarted: .controlStarted
        case .controlPaused: .controlPaused
        case .controlResumed: .controlResumed
        case .controlEnded: .controlEnded
        case .personTookControl: .personTookControl
        case .keptCloneUnseen: .keptCloneUnseen
        case .networkChanged: .networkChanged
        case .clockChanged: .clockChanged
        case .forwardUnavailable: .forwardUnavailable
        case .forwardRefused: .forwardRefused
        case .sharesMounted: .sharesMounted
        case .sharesNotMounted: .sharesNotMounted
        case .shareReplayCollapsed: .shareReplayCollapsed
        case .shareReplayOff: .shareReplayOff
        case .workspacePushed: .workspacePushed
        case .workspaceDiffTaken: .workspaceDiffTaken
        case .workspaceKept: .workspaceKept
        case .workspaceForgotten: .workspaceForgotten
        case .guestKernelFault: .guestKernelFault
        case .microphone: .microphone
        case .soundUnavailable: .soundUnavailable
        case .camera: .camera
        case .suspendable: .suspendable
        case .notStartedAtLogin: .notStartedAtLogin
        case .notStartedWhenReady: .notStartedWhenReady
        case .displayFellBack: .displayFellBack
        case .displayRecovered: .displayRecovered
        case .gpuPages: .gpuPages
        case .windowsDriversInstalling: .windowsDriversInstalling
        case .windowsDriversInstalled: .windowsDriversInstalled
        case .windowsDriversNotInstalled: .windowsDriversNotInstalled
        case .rosettaUnavailable: .rosettaUnavailable
        case .rosettaRegistered: .rosettaRegistered
        case .rosettaNotRegistered: .rosettaNotRegistered
        case .guestRequest: .guestRequest
        case .guestRequestsRefused: .guestRequestsRefused
        case .guestRequestsLimited: .guestRequestsLimited
        case .memoryOverBudget: .memoryOverBudget
        case .memoryWithinBudget: .memoryWithinBudget
        case .egressBlocked: .egressBlocked
        case .egressChanged: .egressChanged
        case .discInserted: .discInserted
        case .discEjected: .discEjected
        case .discUnavailable: .discUnavailable
        case .usbAttached: .usbAttached
        case .usbDetached: .usbDetached
        case .usbNotAttached: .usbNotAttached
        case .screenKeptOn: .screenKeptOn
        case .screenNotKeptOn: .screenNotKeptOn
        case .watchdogRestarting: .watchdogRestarting
        case .watchdogLeftStopped: .watchdogLeftStopped
        case .watchdogRefused: .watchdogRefused
        case .firmwareUpdateStarted: .firmwareUpdateStarted
        case .firmwareUpdated: .firmwareUpdated
        case .firmwareUpdateEnded: .firmwareUpdateEnded
        case .credential: .credential
        case .macOSChanged: .macOSChanged
        case .macOSUpdateNotSaved: .macOSUpdateNotSaved
        case .macOSMemoryShort: .macOSMemoryShort
        case .returnPathsChanged: .returnPathsChanged
        case .returnPathsUnwatched: .returnPathsUnwatched
        }
    }
}

extension VirtualMachineEvent.Kind {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .state: self = .state(try coded.value("state"), detail: try coded.optional("detail"))
        case .agentConnected: self = .agentConnected(agent: try coded.value("agent"))
        case .agentUpdating: self = .agentUpdating(from: try coded.value("from"), to: try coded.value("to"))
        case .agentUpdateFailed: self = .agentUpdateFailed(reason: try coded.value("reason"))
        case .agentLost: self = .agentLost
        case .guestUnresponsive: self = .guestUnresponsive
        case .loginScreen: self = .loginScreen
        case .signedIn: self = .signedIn(user: try coded.value("user"))
        case .locked: self = .locked
        case .unlocked: self = .unlocked
        case .dialogShown: self = .dialogShown(try coded.value("dialog"))
        case .dialogClosed: self = .dialogClosed(try coded.value("dialog"))
        case .displayChanged: self = .displayChanged(try coded.value("display"))
        case .shareUnavailable:
            self = .shareUnavailable(name: try coded.value("name"), reason: try coded.value("reason"))
        case .created: self = .created
        case .deleted: self = .deleted
        case .creationStarted: self = .creationStarted
        case .creationInterrupted: self = .creationInterrupted(try coded.value("interruption"))
        case .compactionStarted: self = .compactionStarted(job: try coded.value("job"))
        case .compactionEnded: self = .compactionEnded
        case .diskGrowthStarted: self = .diskGrowthStarted(job: try coded.value("job"))
        case .diskGrowthEnded: self = .diskGrowthEnded
        case .moveStarted: self = .moveStarted(job: try coded.value("job"))
        case .moveEnded: self = .moveEnded(to: try coded.optional("to"))
        case .diskGrown: self = .diskGrown(size: try coded.value("size"))
        case .partitionGrown:
            self = .partitionGrown(
                volume: try coded.value("volume"), size: try coded.value("size"), free: try coded.value("free"))
        case .partitionGrowthWaits: self = .partitionGrowthWaits(reason: try coded.value("reason"))
        case .partitionGrowthFailed:
            self = .partitionGrowthFailed(reason: try coded.value("reason"), retries: try coded.value("retries"))
        case .diskCounted: self = .diskCounted(extents: try coded.value("extents"))
        case .restarted: self = .restarted(inARow: try coded.optional("inARow"))
        case .resumedFromMemory: self = .resumedFromMemory(try coded.value("memory"))
        case .suspensionDiscarded: self = .suspensionDiscarded
        case .stopCodeShown: self = .stopCodeShown(try coded.value("stopCode"))
        case .snapshotsChanged: self = .snapshotsChanged
        case .settingsChanged: self = .settingsChanged
        case .renamed: self = .renamed(from: try coded.value("from"), to: try coded.value("to"))
        case .hostNameChanged: self = .hostNameChanged(from: try coded.value("from"), to: try coded.value("to"))
        case .automaticSnapshotFailed: self = .automaticSnapshotFailed(reason: try coded.value("reason"))
        case .automaticSnapshotWithoutMemory: self = .automaticSnapshotWithoutMemory(reason: try coded.value("reason"))
        case .retentionFailed: self = .retentionFailed(reason: try coded.value("reason"))
        case .controlStarted: self = .controlStarted(holder: try coded.value("holder"))
        case .controlPaused: self = .controlPaused(holder: try coded.value("holder"))
        case .controlResumed: self = .controlResumed(holder: try coded.value("holder"))
        case .controlEnded: self = .controlEnded(holder: try coded.value("holder"), reason: try coded.value("reason"))
        case .personTookControl: self = .personTookControl
        case .keptCloneUnseen: self = .keptCloneUnseen
        case .networkChanged: self = .networkChanged(try coded.value("network"))
        case .clockChanged: self = .clockChanged(try coded.value("clock"))
        case .forwardUnavailable:
            self = .forwardUnavailable(forward: try coded.value("forward"), reason: try coded.value("reason"))
        case .forwardRefused:
            self = .forwardRefused(forward: try coded.value("forward"), reason: try coded.value("reason"))
        case .sharesMounted:
            self = .sharesMounted(root: try coded.value("root"), remounted: try coded.value("remounted"))
        case .sharesNotMounted: self = .sharesNotMounted(reason: try coded.value("reason"))
        case .shareReplayCollapsed: self = .shareReplayCollapsed(paths: try coded.value("paths"))
        case .shareReplayOff: self = .shareReplayOff(reason: try coded.value("reason"))
        case .workspacePushed:
            self = .workspacePushed(folder: try coded.value("folder"), guestPath: try coded.value("guestPath"))
        case .workspaceDiffTaken:
            self = .workspaceDiffTaken(
                path: try coded.value("path"), changes: try coded.value("changes"),
                returnPaths: try coded.value("returnPaths"), atStop: try coded.value("atStop"))
        case .workspaceKept: self = .workspaceKept(reason: try coded.value("reason"))
        case .workspaceForgotten: self = .workspaceForgotten(reason: try coded.value("reason"))
        case .guestKernelFault: self = .guestKernelFault(try coded.value("fault"))
        case .microphone: self = .microphone(try coded.value("state"))
        case .soundUnavailable: self = .soundUnavailable(reason: try coded.value("reason"))
        case .camera: self = .camera(try coded.value("state"))
        case .suspendable: self = .suspendable(try coded.value("canSuspend"))
        case .notStartedAtLogin: self = .notStartedAtLogin(try coded.value("error"))
        case .notStartedWhenReady: self = .notStartedWhenReady(try coded.value("error"))
        case .displayFellBack: self = .displayFellBack(reason: try coded.value("reason"))
        case .displayRecovered: self = .displayRecovered
        case .gpuPages: self = .gpuPages(fourKiB: try coded.value("fourKiB"))
        case .windowsDriversInstalling:
            self = .windowsDriversInstalling(set: try coded.value("set"), snapshot: try coded.value("snapshot"))
        case .windowsDriversInstalled: self = .windowsDriversInstalled(try coded.value("report"))
        case .windowsDriversNotInstalled:
            self = .windowsDriversNotInstalled(reason: try coded.value("reason"), retries: try coded.value("retries"))
        case .rosettaUnavailable: self = .rosettaUnavailable(try coded.value("availability"))
        case .rosettaRegistered: self = .rosettaRegistered(byGuest: try coded.value("byGuest"))
        case .rosettaNotRegistered: self = .rosettaNotRegistered(reason: try coded.value("reason"))
        case .guestRequest:
            self = .guestRequest(
                action: try coded.value("action"), snapshot: try coded.optional("snapshot"),
                outcome: try coded.value("outcome"))
        case .guestRequestsRefused: self = .guestRequestsRefused(count: try coded.value("count"))
        case .guestRequestsLimited: self = .guestRequestsLimited(count: try coded.value("count"))
        case .memoryOverBudget: self = .memoryOverBudget(try coded.value("memory"))
        case .memoryWithinBudget: self = .memoryWithinBudget(try coded.value("memory"))
        case .egressBlocked: self = .egressBlocked(try coded.value("block"))
        case .egressChanged: self = .egressChanged(try coded.value("change"))
        case .discInserted: self = .discInserted(drive: try coded.value("drive"), name: try coded.value("name"))
        case .discEjected:
            self = .discEjected(
                drive: try coded.value("drive"), name: try coded.value("name"), by: try coded.value("by"))
        case .discUnavailable:
            self = .discUnavailable(
                drive: try coded.value("drive"), name: try coded.value("name"), reason: try coded.value("reason"))
        case .usbAttached: self = .usbAttached(device: try coded.value("device"), again: try coded.value("again"))
        case .usbDetached: self = .usbDetached(device: try coded.value("device"), reason: try coded.value("reason"))
        case .usbNotAttached:
            self = .usbNotAttached(device: try coded.value("device"), reason: try coded.value("reason"))
        case .screenKeptOn: self = .screenKeptOn(account: try coded.optional("account"))
        case .screenNotKeptOn: self = .screenNotKeptOn(reason: try coded.value("reason"))
        case .watchdogRestarting: self = .watchdogRestarting(count: try coded.value("count"))
        case .watchdogRefused: self = .watchdogRefused(try coded.value("error"))
        case .watchdogLeftStopped: self = .watchdogLeftStopped(try coded.value("error"))
        case .firmwareUpdateStarted: self = .firmwareUpdateStarted(job: try coded.value("job"))
        case .firmwareUpdated:
            self = .firmwareUpdated(
                from: try coded.optional("from"), to: try coded.value("to"), bitLocker: try coded.value("bitLocker"))
        case .firmwareUpdateEnded: self = .firmwareUpdateEnded
        case .credential: self = .credential(try coded.value("event"))
        case .macOSChanged:
            self = .macOSChanged(
                from: try coded.value("from"), to: try coded.value("to"), wayBack: try coded.optional("wayBack"))
        case .macOSUpdateNotSaved:
            self = .macOSUpdateNotSaved(offered: try coded.optional("offered"), reason: try coded.value("reason"))
        case .macOSMemoryShort: self = .macOSMemoryShort(try coded.value("memory"))
        case .returnPathsChanged: self = .returnPathsChanged(try coded.value("report"))
        case .returnPathsUnwatched:
            self = .returnPathsUnwatched(share: try coded.value("share"), reason: try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .agentLost, .guestUnresponsive, .loginScreen, .locked, .unlocked, .created, .deleted, .creationStarted,
            .compactionEnded, .diskGrowthEnded, .suspensionDiscarded, .snapshotsChanged, .settingsChanged,
            .personTookControl, .keptCloneUnseen, .displayRecovered, .firmwareUpdateEnded:
            try CaseEncoder.name(encodedCase, to: encoder)
        case .state(let state, let detail):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(state, "state")
            try values.encodeIfPresent(detail, "detail")
        case .agentConnected(let agent):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(agent, "agent")
        case .agentUpdating(let from, let to):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(from, "from")
            try values.encode(to, "to")
        case .agentUpdateFailed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .signedIn(let user):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(user, "user")
        case .dialogShown(let dialog):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(dialog, "dialog")
        case .dialogClosed(let dialog):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(dialog, "dialog")
        case .displayChanged(let display):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(display, "display")
        case .shareUnavailable(let name, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(name, "name")
            try values.encode(reason, "reason")
        case .creationInterrupted(let interruption):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(interruption, "interruption")
        case .compactionStarted(let job):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(job, "job")
        case .diskGrowthStarted(let job):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(job, "job")
        case .moveStarted(let job):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(job, "job")
        case .firmwareUpdateStarted(let job):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(job, "job")
        case .firmwareUpdated(let from, let to, let bitLocker):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(from, "from")
            try values.encode(to, "to")
            try values.encode(bitLocker, "bitLocker")
        case .moveEnded(let to):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(to, "to")
        case .renamed(let from, let to), .hostNameChanged(let from, let to):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(from, "from")
            try values.encode(to, "to")
        case .diskGrown(let size):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(size, "size")
        case .partitionGrown(let volume, let size, let free):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(volume, "volume")
            try values.encode(size, "size")
            try values.encode(free, "free")
        case .partitionGrowthWaits(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .partitionGrowthFailed(let reason, let retries):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
            try values.encode(retries, "retries")
        case .diskCounted(let extents):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(extents, "extents")
        case .restarted(let inARow):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(inARow, "inARow")
        case .resumedFromMemory(let memory):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(memory, "memory")
        case .stopCodeShown(let stopCode):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(stopCode, "stopCode")
        case .automaticSnapshotFailed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .automaticSnapshotWithoutMemory(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .retentionFailed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .controlStarted(let holder):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(holder, "holder")
        case .controlPaused(let holder):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(holder, "holder")
        case .controlResumed(let holder):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(holder, "holder")
        case .controlEnded(let holder, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(holder, "holder")
            try values.encode(reason, "reason")
        case .networkChanged(let network):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(network, "network")
        case .clockChanged(let clock):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(clock, "clock")
        case .forwardUnavailable(let forward, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(forward, "forward")
            try values.encode(reason, "reason")
        case .forwardRefused(let forward, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(forward, "forward")
            try values.encode(reason, "reason")
        case .sharesMounted(let root, let remounted):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(root, "root")
            try values.encode(remounted, "remounted")
        case .sharesNotMounted(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .shareReplayCollapsed(let paths):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(paths, "paths")
        case .shareReplayOff(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .workspacePushed(let folder, let guestPath):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(folder, "folder")
            try values.encode(guestPath, "guestPath")
        case .workspaceDiffTaken(let path, let changes, let returnPaths, let atStop):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(path, "path")
            try values.encode(changes, "changes")
            try values.encode(returnPaths, "returnPaths")
            try values.encode(atStop, "atStop")
        case .workspaceKept(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .workspaceForgotten(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .guestKernelFault(let fault):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(fault, "fault")
        case .microphone(let state):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(state, "state")
        case .soundUnavailable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .camera(let state):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(state, "state")
        case .suspendable(let canSuspend):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(canSuspend, "canSuspend")
        case .notStartedAtLogin(let error), .notStartedWhenReady(let error):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(error, "error")
        case .displayFellBack(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .gpuPages(let fourKiB):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(fourKiB, "fourKiB")
        case .windowsDriversInstalling(let set, let snapshot):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(set, "set")
            try values.encode(snapshot, "snapshot")
        case .windowsDriversInstalled(let report):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(report, "report")
        case .windowsDriversNotInstalled(let reason, let retries):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
            try values.encode(retries, "retries")
        case .rosettaUnavailable(let availability):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(availability, "availability")
        case .rosettaRegistered(let byGuest):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(byGuest, "byGuest")
        case .rosettaNotRegistered(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .guestRequest(let action, let snapshot, let outcome):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(action, "action")
            try values.encodeIfPresent(snapshot, "snapshot")
            try values.encode(outcome, "outcome")
        case .guestRequestsRefused(let count):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(count, "count")
        case .guestRequestsLimited(let count):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(count, "count")
        case .memoryOverBudget(let memory):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(memory, "memory")
        case .memoryWithinBudget(let memory):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(memory, "memory")
        case .egressBlocked(let block):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(block, "block")
        case .egressChanged(let change):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(change, "change")
        case .discInserted(let drive, let name):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(drive, "drive")
            try values.encode(name, "name")
        case .discEjected(let drive, let name, let by):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(drive, "drive")
            try values.encode(name, "name")
            try values.encode(by, "by")
        case .discUnavailable(let drive, let name, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(drive, "drive")
            try values.encode(name, "name")
            try values.encode(reason, "reason")
        case .usbAttached(let device, let again):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(device, "device")
            try values.encode(again, "again")
        case .usbDetached(let device, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(device, "device")
            try values.encode(reason, "reason")
        case .usbNotAttached(let device, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(device, "device")
            try values.encode(reason, "reason")
        case .screenKeptOn(let account):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(account, "account")
        case .screenNotKeptOn(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .watchdogRestarting(let count):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(count, "count")
        case .watchdogRefused(let error):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(error, "error")
        case .watchdogLeftStopped(let error):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(error, "error")
        case .credential(let event):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(event, "event")
        case .macOSChanged(let from, let to, let wayBack):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(from, "from")
            try values.encode(to, "to")
            try values.encodeIfPresent(wayBack, "wayBack")
        case .macOSUpdateNotSaved(let offered, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encodeIfPresent(offered, "offered")
            try values.encode(reason, "reason")
        case .macOSMemoryShort(let memory):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(memory, "memory")
        case .returnPathsChanged(let report):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(report, "report")
        case .returnPathsUnwatched(let share, let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(share, "share")
            try values.encode(reason, "reason")
        }
    }
}
