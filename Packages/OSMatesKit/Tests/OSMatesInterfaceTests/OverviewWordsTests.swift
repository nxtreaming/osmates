import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct OverviewWordsTests {
    static func creation(_ step: CreationStep, image: String) -> LibraryEntry {
        let request = MachineRequest(name: "dev", image: image, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        let listing = LibraryListing(
            machines: [],
            creations: [
                CreationStatus(creation: MachineCreation(request: request), state: .inProgress(step: step, job: nil))
            ])
        return LibraryEntry.items(from: listing, templates: MachineTemplate.catalog())[0]
    }

    // A Linux desktop's set-up is not macOS'; a download loses nothing kept, so nothing asks.
    @Test func stoppingACreationNamesWhatInstalls() throws {
        let desktop = try #require(
            ConfirmationWords.stopCreating(Self.creation(.installingDesktop(fraction: 0.3), image: "debian-13-desktop"))
        )
        #expect(desktop.title == "Stop setting up “dev”?")
        let windows = try #require(ConfirmationWords.stopCreating(Self.creation(.installingWindows, image: "windows")))
        #expect(windows.title == "Stop installing Windows on “dev”?")
        let macOS = try #require(
            ConfirmationWords.stopCreating(Self.creation(.installingMacOS(fraction: 0.5), image: "macos")))
        #expect(macOS.title == "Stop installing macOS on “dev”?" && macOS.action == "Stop Creating")
        #expect(
            ConfirmationWords.stopCreating(Self.creation(.downloading(received: 1, total: 2), image: "debian-13"))
                == nil)
    }

    // Without osmatesd's count, the alert names the snapshots without one.
    @Test func deletingSaysWhatGoes() {
        #expect(
            ConfirmationWords.delete(machine: "dev", isCreation: false, snapshots: nil, savesPassword: false).message
                == "Its disk and its snapshots are deleted. You can’t undo this.")
        #expect(
            ConfirmationWords.delete(machine: "dev", isCreation: false, snapshots: 0, savesPassword: false).message
                == "Its disk is deleted. You can’t undo this.")
        #expect(
            ConfirmationWords.delete(machine: "dev", isCreation: false, snapshots: 3, savesPassword: true).message
                == "Its disk, its 3 snapshots and its saved password are deleted. You can’t undo this.")
        let creation = ConfirmationWords.delete(machine: "dev", isCreation: true, snapshots: 0, savesPassword: true)
        #expect(creation.title == "Delete “dev”?" && creation.message.hasPrefix("What it made so far"))
    }

    // Each ask reads the machine osmatesd last gave: stopped, nothing is turned off; started since, it is; unknown, the
    // words say both (ADR-0077 point 10).
    @MainActor
    @Test func undoingASessionReadsTheMachineAsItIsNow() {
        let configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "alex"))
        var snapshot = SnapshotRecord(
            name: "Before Codex", createdAt: .now, includesMemory: false,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil))
        snapshot.session = AgentSessionMark(
            clientKey: "codex", clientName: "Codex",
            session: .process(MachineOwner(processIdentifier: 500, startedAt: .now)),
            startedAt: .now)
        func info(_ state: VirtualMachineState) -> MachineInfo {
            MachineInfo(
                status: VirtualMachineStatus(id: configuration.id, name: "dev", state: state),
                configuration: configuration)
        }
        let powerCut = "turned off without shutting down"

        let stopped = ConfirmationWords.undoAgentSession(of: "dev", to: snapshot, info: info(.stopped))
        #expect(stopped.title == "Undo Codex’s session on “dev”?" && !stopped.message.contains(powerCut))
        let running = ConfirmationWords.undoAgentSession(of: "dev", to: snapshot, info: info(.running))
        #expect(running.message.contains("It’s \(powerCut)"))
        let unknown = ConfirmationWords.undoAgentSession(of: "dev", to: snapshot, info: nil)
        #expect(unknown.message.contains("If it’s running, it’s \(powerCut)"))
    }

    @Test func compactingSaysWhatItNeeds() {
        let plan = LibraryModel.CompactionPlan(neededSpace: 53 << 30, keptByCopies: 50 << 30, littleRoomLeft: 12 << 30)
        let words = ConfirmationWords.compact(machine: "dev", plan: plan)
        #expect(words.title == "Compact the disk of “dev”?" && words.action == "Compact")
        #expect(
            words.message.contains(Formats.fileSize(53 << 30)) && words.message.contains(Formats.fileSize(12 << 30)))
        #expect(words.message.contains(Formats.fileSize(50 << 30)))
        #expect(ConfirmationWords.compact(machine: "dev", plan: nil).message.hasSuffix("It takes several minutes."))
    }

    @Test func noWordHasADashOrAMiddleDot() {
        let entry = Self.creation(.preparing, image: "debian-13")
        let words: [String] =
            DiscNotNow.allCases.map(OverviewWords.disc)
            + [
                OverviewWords.kept(because: "it stopped"), OverviewWords.keptDetail,
                OverviewWords.agentInstall(.linux, imported: false).explanation,
                OverviewWords.agentInstall(.linux, imported: true).explanation,
                OverviewWords.agentInstall(.windows, imported: true).explanation,
                OverviewWords.agentInstall(.macOS, imported: false).explanation, OverviewWords.snapshots(1),
                OverviewWords.snapshots(3), OverviewWords.disk(size: 8 << 30, allocated: 1 << 30),
                ConfirmationWords.startFromDisk(machine: "dev").message,
            ] + [OverviewWords.sshNote(entry)].compactMap(\.self)
        for word in words {
            #expect(!word.isEmpty && !word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }

    // A disc's words for each reason the engine gives (ADR-0152).
    @Test func eachDiscReasonHasWords() {
        #expect(Set(DiscNotNow.allCases.map(OverviewWords.disc)).count == DiscNotNow.allCases.count)
        #expect(OverviewWords.disc(LibraryEntry.DiscBlock.paused) == OverviewWords.disc(DiscNotNow.paused))
    }

    @Test func aMachineFromASpecFileOrATemporaryOneSaysHowLongItStays() {
        var temporary = MachineOverviewFactsWords.entry(ephemeral: true)
        #expect(OverviewWords.origin(temporary) == "Deleted when it stops.")
        temporary.configuration = nil
        temporary.isInLibrary = false
        #expect(OverviewWords.origin(temporary)?.hasPrefix("Runs from a spec file") == true)
        #expect(OverviewWords.origin(MachineOverviewFactsWords.entry(ephemeral: false)) == nil)
    }

    @Test func anAgentSandboxSaysWhatItShares() {
        var sandbox = MachineOverviewFactsWords.entry(ephemeral: true)
        #expect(OverviewWords.lifetime(sandbox) == "Temporary")
        sandbox.configuration?.preset = .agentSandbox
        #expect(OverviewWords.lifetime(sandbox) == "Agent Sandbox")
        #expect(
            OverviewWords.origin(sandbox)
                == "Deleted when it stops. It shares no folders or clipboard with this Mac, and its network access is "
                + "never open.")
        sandbox.isInLibrary = false
        #expect(OverviewWords.lifetime(sandbox) == "Not in Library")
    }
}

enum MachineOverviewFactsWords {
    static func entry(ephemeral: Bool) -> LibraryEntry {
        let configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "alex"), isEphemeral: ephemeral)
        let status = VirtualMachineStatus(id: configuration.id, name: "dev", state: .stopped)
        return LibraryEntry.items(
            from: LibraryListing(
                machines: [ListedMachine(status: status, configuration: configuration)], creations: []),
            templates: [])[0]
    }
}
