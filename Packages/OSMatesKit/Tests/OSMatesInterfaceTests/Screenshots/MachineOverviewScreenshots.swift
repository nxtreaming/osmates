import AppKit
import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Overview, Info and creation details at the library's default and smallest sizes, in light and dark.
// The inspector draws separately because its split-view column and toolbar button need an interactive session.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineOverviewScreenshots {
    let screenshots = Screenshots()

    @Test func overview() async throws {
        for (state, facts) in OverviewFixtures.overviews() + OverviewFixtures.newOverviews() {
            let view = MachineOverview(facts)
            try expectDrawn(
                await screenshots.shoot(view, surface: "overview", state: state, size: OverviewFixtures.size))
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "overview", state: state, size: OverviewFixtures.smallest, small: true))
            try expectDrawn(
                await screenshots.shoot(view, surface: "overview", state: "\(state)-full", size: OverviewFixtures.full))
        }
    }

    @Test func infoInspector() async throws {
        for (state, facts) in OverviewFixtures.inspectors() {
            let view = MachineInfoInspector(facts)
            try expectDrawn(
                await screenshots.shoot(view, surface: "info-inspector", state: state, size: OverviewFixtures.inspector)
            )
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "info-inspector", state: state, size: OverviewFixtures.smallestInspector,
                    small: true))
        }
    }

    @Test func creation() async throws {
        for (state, creation) in OverviewFixtures.creations() {
            let view = CreationDetail(
                creation.entry, thumbnail: creation.thumbnail, refusal: creation.refusal,
                startsWhenReady: creation.startsWhenReady)
            try expectDrawn(
                await screenshots.shoot(view, surface: "creation", state: state, size: OverviewFixtures.size))
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "creation", state: state, size: OverviewFixtures.smallest, small: true))
        }
    }
}

// Synthetic machines keep personal data out of screenshots.
@MainActor
enum OverviewFixtures {
    // The detail column of the library's default window, and of its smallest one.
    static let size = CGSize(width: 820, height: 700)
    static let smallest = CGSize(width: 460, height: 520)
    // The whole form, below the window's fold too.
    static let full = CGSize(width: 820, height: 1800)
    static let inspector = CGSize(width: 300, height: 700)
    static let smallestInspector = CGSize(width: 240, height: 520)

    static let gib: UInt64 = 1 << 30
    static let now = Date(timeIntervalSince1970: 1_793_000_000)
    static let build = "4f9c2a7e11d05b3c8e6f0a9d2b7c4e1f5a8d3c6b9e2f7a0d4c1b8e5f2a9d6c3b"

    struct Creation {
        var entry: LibraryEntry
        var thumbnail: MachineThumbnail?
        var refusal: Explanation?
        var startsWhenReady = false
    }

    static func configuration(
        _ name: String, _ system: GuestOperatingSystem, display: DisplaySpec?, source: ImageSource? = nil,
        ephemeral: Bool = false
    ) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: system == .linux ? 2 : 4,
            memorySize: (system == .linux ? 4 : 8) * gib, diskSize: 64 * gib, network: nil, display: display,
            source: source, account: GuestAccount(user: "alex"), createdAt: now.addingTimeInterval(-9 * 86_400),
            isEphemeral: ephemeral)
    }

    static func entry(
        _ configuration: MachineConfiguration?, state: VirtualMachineState, name: String? = nil,
        detail: String? = nil, failure: Explanation? = nil, suspension: Suspension? = nil,
        control: ControlSummary? = nil, compaction: Bool = false
    ) -> LibraryEntry {
        let name = configuration?.name ?? name ?? "machine"
        var status = VirtualMachineStatus(
            id: configuration?.id ?? VirtualMachineID(), name: name, state: state,
            workerProcessIdentifier: state.isFinal ? nil : 4242, control: control)
        status.detail = detail
        status.failure = failure
        status.suspension = suspension
        if configuration == nil {
            status.display = DisplaySpec(width: 1280, height: 800)
        }
        let listed = ListedMachine(
            status: status, configuration: configuration, compaction: compaction ? JobID() : nil,
            ssh: configuration.map { SSHNames(machine: $0.name) })
        var entry = LibraryEntry.items(
            from: LibraryListing(machines: [listed], creations: []), templates: MachineTemplate.catalog())[0]
        if compaction {
            entry.compaction?.fraction = 0.42
        }
        return entry
    }

    static func agent(_ system: GuestOperatingSystem, address: String, hostname: String) -> GuestAgentStatus {
        GuestAgentStatus(
            identity: GuestAgentIdentity(
                version: "1.4.0", build: try! GuestAgentBuild(build), system: system, architecture: "aarch64"),
            guest: GuestInfo(
                hostname: hostname, operatingSystem: "\(system)", kernel: "6.12",
                addresses: [GuestAddress(interface: "enp0s1", address: address)]))
    }

    static func ssh(_ name: String, address: String?, byName: Bool = true) -> MachineOverviewFacts.SSH {
        MachineOverviewFacts.SSH(
            address: address.flatMap(IPv4Address.init), command: byName ? "ssh \(name)" : "osmates ssh \(name)",
            hostName: name, byName: byName, hasVSCode: true)
    }

    static func disk(_ configuration: MachineConfiguration, allocated: UInt64, fragmented: Bool = false) -> DiskUsage {
        DiskUsage(
            size: configuration.diskSize, allocated: allocated,
            layout: fragmented ? DiskLayout(extents: 300_000, compactedSize: allocated + gib) : nil,
            volumeAvailable: 400 * gib)
    }

    static func space(_ bytes: UInt64, snapshots: UInt64 = 0) -> MachineSpace {
        MachineSpace(
            bundle: SpaceUsage(logical: bytes, allocated: bytes),
            snapshots: snapshots == 0
                ? [] : [SnapshotSpace(id: UUID(), usage: SpaceUsage(logical: snapshots, allocated: snapshots))])
    }

    static func lease(_ machine: VirtualMachineID, paused: Bool = false) -> MachineLease {
        MachineLease(
            machine: machine,
            holder: LeaseHolder(
                session: .process(MachineOwner(processIdentifier: 500, startedAt: now)), clientKey: "claude",
                name: "Claude Code",
                displayName: "“Claude Code” by Anthropic PBC"),
            acquiredAt: now.addingTimeInterval(-25 * 60), pausedSince: paused ? now : nil)
    }

    static func memory(_ configuration: MachineConfiguration, footprint: UInt64) -> MachineMemory {
        let engine = configuration.engine
        let allowance = engine == .hypervisor ? MemoryBudget.engineAllowance : MemoryBudget.virtualizationAllowance
        var budget = MemoryBudget(
            for: VirtualMachineSpec(
                name: configuration.name, cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                boot: engine == .hypervisor
                    ? .firmware(
                        FirmwareBoot(
                            code: URL(filePath: "/Users/alex/code.fd"), variables: URL(filePath: "/Users/alex/vars.fd"))
                    )
                    : .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Users/alex/Image"), commandLine: ""))),
            allowance: allowance)
        budget.engine = engine
        return MachineMemory(footprint: footprint, peak: footprint, budget: budget, isOverBudget: false)
    }

    static var windowsSetup: WindowsSetup {
        WindowsSetup(
            imageIndex: 6, imageEditionID: "Professional", edition: "Professional", language: "en-US",
            region: "en-US", keyboards: ["0409:00000409"], timeZone: "Pacific Standard Time")
    }

    static var macOSLocale: MacOSLocale {
        MacOSLocale(
            languages: ["en-US"], region: "en_US", timeZone: "America/Los_Angeles",
            keyboardLayouts: [MacOSLocale.us], systemLanguage: "en-US")
    }

    // A desktop's screen: a window on a plain background.
    static func thumbnail(width: Int = 1280, height: Int = 800) -> MachineThumbnail {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor(srgbRed: 0.18, green: 0.36, blue: 0.52, alpha: 1).setFill()
            rect.fill()
            NSColor(white: 0.95, alpha: 1).setFill()
            NSRect(x: rect.width * 0.18, y: rect.height * 0.2, width: rect.width * 0.6, height: rect.height * 0.6)
                .fill()
            NSColor(white: 0.82, alpha: 1).setFill()
            NSRect(x: rect.width * 0.18, y: rect.height * 0.74, width: rect.width * 0.6, height: rect.height * 0.06)
                .fill()
            NSColor(white: 0.1, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.06).fill()
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return MachineThumbnail(png: rep.representation(using: .png, properties: [:])!, takenAt: now)
    }

    static func overviews() -> [(String, MachineOverviewFacts)] {
        let display = DisplaySpec(width: 1280, height: 800)
        let ubuntu = configuration(
            "ubuntu", .linux, display: display, source: ImageSource(image: "ubuntu-26.04-desktop"))
        let windows = configuration(
            "windows-11", .windows, display: display, source: ImageSource(image: "windows", windows: windowsSetup))
        let debian = configuration("debian", .linux, display: nil, source: ImageSource(image: "debian-13"))
        let fedora = configuration("fedora", .linux, display: nil, source: ImageSource(image: "fedora-44"))
        let macOS = configuration(
            "macos", .macOS, display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(image: "macos", build: "26B70", macOSLocale: macOSLocale))

        let running = entry(ubuntu, state: .running)
        var runningInfo = MachineInfo(status: status(running), configuration: ubuntu)
        runningInfo.agent = agent(.linux, address: "192.168.64.12", hostname: "ubuntu")
        runningInfo.disk = disk(ubuntu, allocated: 14 * gib)
        runningInfo.space = space(15 * gib)
        runningInfo.memory = memory(ubuntu, footprint: 420 << 20)

        let stopped = entry(windows, state: .stopped)
        var stoppedInfo = MachineInfo(status: status(stopped), configuration: windows)
        stoppedInfo.disk = disk(windows, allocated: 38 * gib)
        stoppedInfo.space = space(41 * gib, snapshots: 3 * gib)
        stoppedInfo.snapshots = [snapshot("Before updates", windows)]

        let failure = Explanation(
            problem: "fedora could not start: the network “lab” is not on this Mac.",
            suggestion: "Start it without a network, or create the network in Machine Settings.",
            actions: [.start(machine: "fedora", withoutNetwork: true, queue: false)], kind: .failed)
        let failed = entry(fedora, state: .failed, detail: failure.description, failure: failure)
        var failedInfo = MachineInfo(status: status(failed), configuration: fedora)
        failedInfo.disk = disk(fedora, allocated: 3 * gib)

        let suspended = entry(
            macOS, state: .suspended,
            suspension: Suspension(
                savedAt: now.addingTimeInterval(-3 * 3600), hostBuild: "26B70", bytes: 8 * gib, flushed: true,
                networkPath: .direct))
        var suspendedInfo = MachineInfo(status: status(suspended), configuration: macOS)
        suspendedInfo.disk = disk(macOS, allocated: 46 * gib)
        suspendedInfo.space = space(55 * gib)

        let headless = entry(debian, state: .running)
        var headlessInfo = MachineInfo(status: status(headless), configuration: debian)
        headlessInfo.agent = agent(.linux, address: "192.168.64.7", hostname: "debian")
        headlessInfo.disk = disk(debian, allocated: 2 * gib)
        headlessInfo.memory = memory(debian, footprint: 310 << 20)

        let control = ControlSummary(lease(windows.id))
        let driven = entry(windows, state: .running, control: control)
        var drivenInfo = MachineInfo(status: status(driven), configuration: windows)
        drivenInfo.agent = agent(.windows, address: "192.168.64.20", hostname: "WINDOWS-11")
        drivenInfo.control = lease(windows.id)
        drivenInfo.snapshots = [sessionSnapshot(windows)]
        drivenInfo.activity = MachineActivity(
            elapsed: Milliseconds(5000), guestCPUs: 4, guestBusy: 0.37, macCPU: 1.12, watts: 6.4)
        drivenInfo.memory = memory(windows, footprint: 8 * gib + (300 << 20))
        drivenInfo.disk = disk(windows, allocated: 38 * gib)

        var fragmentedInfo = stoppedInfo
        fragmentedInfo.disk = disk(windows, allocated: 50 * gib, fragmented: true)
        let compacting = entry(windows, state: .stopped, compaction: true)
        var compactingInfo = fragmentedInfo
        compactingInfo.status = status(compacting)
        var exporting = entry(windows, state: .stopped)
        exporting.export = LibraryEntry.Export(
            job: JobID(), fraction: 0.31, message: "Exporting the disk, 11.8 of 38.0 GB")

        return [
            (
                "running",
                facts(running, runningInfo, thumbnail: thumbnail(), ssh: ssh("ubuntu", address: "192.168.64.12"))
            ),
            ("stopped", facts(stopped, stoppedInfo, thumbnail: thumbnail(), ssh: ssh("windows-11", address: nil))),
            ("failed", facts(failed, failedInfo, ssh: ssh("fedora", address: nil))),
            ("suspended", facts(suspended, suspendedInfo, thumbnail: thumbnail(), ssh: ssh("macos", address: nil))),
            ("headless", facts(headless, headlessInfo, ssh: ssh("debian", address: "192.168.64.7", byName: false))),
            (
                "agent-driven",
                facts(driven, drivenInfo, thumbnail: thumbnail(), ssh: ssh("windows-11", address: "192.168.64.20"))
            ),
            (
                "compaction-offered",
                facts(stopped, fragmentedInfo, thumbnail: thumbnail(), ssh: ssh("windows-11", address: nil))
            ),
            (
                "compaction-in-progress",
                facts(compacting, compactingInfo, thumbnail: thumbnail(), ssh: ssh("windows-11", address: nil))
            ),
            (
                "export-in-progress",
                facts(exporting, stoppedInfo, thumbnail: thumbnail(), ssh: ssh("windows-11", address: nil))
            ),
        ]
    }

    static func creations() -> [(String, Creation)] {
        let installing = MachineCreation(
            request: MachineRequest(
                name: "macos", image: "macos", cpuCount: 4, memorySize: 8 * gib, diskSize: 64 * gib,
                display: DisplaySpec(width: 1920, height: 1200, scale: 2)),
            startedAt: now, macOSLocale: macOSLocale)
        var windowsRequest = MachineRequest(
            name: "windows-11", image: "windows", cpuCount: 4, memorySize: 8 * gib, diskSize: 64 * gib,
            display: DisplaySpec(width: 1280, height: 800))
        windowsRequest.image = "windows"
        let interrupted = MachineCreation(
            request: windowsRequest, startedAt: now,
            installationFile: InstallationFileRecord(name: "Win11_25H2_English_Arm64.iso", size: 7 * gib),
            windowsSetup: windowsSetup)
        let listing = LibraryListing(
            machines: [],
            creations: [
                CreationStatus(
                    creation: installing, state: .inProgress(step: .installingMacOS(fraction: 0.47), job: JobID())),
                CreationStatus(
                    creation: interrupted,
                    state: .interrupted(.installationFileNeeded("Win11_25H2_English_Arm64.iso"))),
            ])
        let entries = LibraryEntry.items(from: listing, templates: MachineTemplate.catalog())
        let refusal = OpenedFileProblem.wrongKind(.iso).explanation(file: "notes.txt")
        return [
            ("in-progress", Creation(entry: entries[0], thumbnail: thumbnail(), startsWhenReady: true)),
            ("interrupted", Creation(entry: entries[1], refusal: refusal)),
        ]
    }

    static func facts(
        _ entry: LibraryEntry, _ info: MachineInfo, thumbnail: MachineThumbnail? = nil, ssh: MachineOverviewFacts.SSH,
        stale: Bool = false
    ) -> MachineOverviewFacts {
        MachineOverviewFacts(entry: entry, info: info, infoIsStale: stale, thumbnail: thumbnail, ssh: ssh)
    }

    static func status(_ entry: LibraryEntry) -> VirtualMachineStatus {
        VirtualMachineStatus(id: entry.id, name: entry.name, state: .stopped)
    }

    static func snapshot(_ name: String, _ configuration: MachineConfiguration) -> SnapshotRecord {
        SnapshotRecord(
            name: name, createdAt: now.addingTimeInterval(-2 * 86_400), includesMemory: false,
            hardware: MachineHardware(
                cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                diskSize: configuration.diskSize, display: configuration.display))
    }

    static func sessionSnapshot(_ configuration: MachineConfiguration) -> SnapshotRecord {
        var record = snapshot("Before Claude Code", configuration)
        record.createdAt = now.addingTimeInterval(-25 * 60)
        record.session = AgentSessionMark(
            clientKey: "claude", clientName: "Claude Code",
            session: .process(MachineOwner(processIdentifier: 500, startedAt: now)),
            startedAt: now.addingTimeInterval(-25 * 60))
        return record
    }
}

private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
    try #require(shots.count == Screenshots.Appearance.allCases.count)
    for shot in shots {
        #expect(!shot.windowWasShown, "\(shot.name)")
        #expect(shot.png.count > 1_000, "\(shot.name)")
    }
}

extension OverviewFixtures {
    // A throwaway clone osmatesd kept with its workspace, and a machine whose last refresh failed.
    static func newOverviews() -> [(String, MachineOverviewFacts)] {
        var clone = configuration("debian-clone-1", .linux, display: nil, source: ImageSource(image: "debian-13"))
        clone.isEphemeral = true
        clone.workspace = WorkspaceRecord(
            folder: "/Users/alex/src/site", guestPath: "/home/alex/site", isGitWorkTree: true, files: 214,
            bytes: 3 << 20, outstanding: "it stopped without OSMates stopping it")
        clone.origin = MachineOrigin(machine: VirtualMachineID(), name: "debian")
        let kept = entry(clone, state: .stopped)
        var keptInfo = MachineInfo(status: status(kept), configuration: clone)
        keptInfo.disk = disk(clone, allocated: 1 * gib)

        let debian = configuration("debian", .linux, display: nil, source: ImageSource(image: "debian-13"))
        let stopped = entry(debian, state: .stopped)
        var info = MachineInfo(status: status(stopped), configuration: debian)
        info.disk = disk(debian, allocated: 2 * gib)
        return [
            ("temporary-kept", facts(kept, keptInfo, ssh: ssh("debian-clone-1", address: nil))),
            ("out-of-date", facts(stopped, info, ssh: ssh("debian", address: nil), stale: true)),
        ]
    }

    static func inspectors() -> [(String, MachineOverviewFacts)] {
        let overviews = Dictionary(uniqueKeysWithValues: overviews())
        var imported = configuration("fedora", .linux, display: nil, source: ImageSource(image: "linux"))
        imported.imported = ImportRecord(
            from: "Fedora.vmwarevm", system: .linux, format: .vmdkSparse, identity: .kept,
            leftBehind: [.snapshots(2), .appSettings], bitLocker: false)
        imported.dataDisks = [DataDisk(file: "disk-2.img", size: 32 * gib, from: "Fedora-1.vmdk")]
        let importedEntry = entry(imported, state: .stopped)
        var importedInfo = MachineInfo(status: status(importedEntry), configuration: imported)
        importedInfo.disk = disk(imported, allocated: 9 * gib)
        importedInfo.dataDisks = [DataDiskUsage(number: 2, size: 32 * gib, allocated: 5 * gib, from: "Fedora-1.vmdk")]
        let spec = entry(nil, state: .running, name: "ci-runner")
        let new = Dictionary(uniqueKeysWithValues: newOverviews())
        return [
            ("windows", overviews["stopped"]!),
            ("macos", overviews["suspended"]!),
            ("linux-running", overviews["running"]!),
            ("imported", facts(importedEntry, importedInfo, ssh: ssh("fedora", address: nil))),
            ("temporary", new["temporary-kept"]!),
            ("not-in-library", facts(spec, MachineInfo(status: status(spec)), ssh: ssh("ci-runner", address: nil))),
        ]
    }
}
