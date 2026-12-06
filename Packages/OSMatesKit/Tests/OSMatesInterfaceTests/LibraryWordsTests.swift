import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// The library window's words and the engine's actions as its menus, toolbar and context menu show them (ADR-0155).
@MainActor
@Suite struct LibraryWordsTests {
    static let items = LibraryFixtures.items()

    func entry(_ name: String) throws -> LibraryEntry {
        try #require(Self.items.first { $0.name == name })
    }

    @Test func aRowSaysThePhaseAndVoiceOverWhatQualifiesIt() throws {
        let ubuntu = try entry("Ubuntu")
        #expect(LibraryWords.status(of: ubuntu) == "Running")
        #expect(LibraryWords.accessibilityStatus(of: ubuntu) == "Running, Claude Code is using it")
        #expect(LibraryWords.status(of: try entry("macOS for Xcode")) == "Suspended")
        #expect(LibraryWords.status(of: try entry("Fedora")) == "Downloading 34%")
        #expect(LibraryWords.status(of: try entry("Máy ảo của tôi")) == "Failed")
    }

    // The search matches "Unknown system", the word of a machine osmatesd does not describe.
    @Test func theSearchMatchesTheRowsWords() throws {
        let words = LibraryWords.rowWords
        let ci = try entry("ci-runner")
        #expect(words.system(ci.system) == "Unknown system")
        #expect(ci.matches("unknown", statusText: words.status, systemText: words.system))
        #expect(
            try entry("Windows 11").matches("windows stopped", statusText: words.status, systemText: words.system))
        #expect(try entry("Ubuntu").matches("claude", statusText: words.status, systemText: words.system))
        // And the host name (ADR-0235).
        #expect(
            try entry("Máy ảo của tôi").matches("may-ao", statusText: words.status, systemText: words.system))
    }

    @Test func theSearchFieldSaysWhatItFilters() {
        #expect(LibraryWords.searchPrompt(SidebarItem.machine(VirtualMachineID()).scope) == "Search Machines")
        #expect(LibraryWords.searchPrompt(SidebarItem.remoteMac(RemoteDeviceID()).scope) == "Search Machines")
        #expect(LibraryWords.searchPrompt(SidebarItem.activity.scope) == "Search Activity")
        #expect(LibraryWords.searchPrompt(SidebarItem.recordings.scope) == "Search Recordings")
        #expect(LibraryWords.searchPrompt(SidebarItem.permissions.scope) == "Search Permissions")
        #expect(LibraryWords.searchPrompt(SidebarItem.credentials.scope) == "Search Credentials")
    }

    // The badge alone reads only its number.
    @Test func thePermissionsBadgeReadsWhatWaits() {
        #expect(LibraryWords.waiting(2) == "2 waiting")
        #expect(LibraryWords.title(of: .permissions) == "Permissions")
        #expect(LibraryWords.title(of: .machine(VirtualMachineID())) == nil)
    }

    @Test func aDiscInTheDriveIsChanged() {
        #expect(LibraryWords.title(of: .insertDisc, hasDisc: false) == "Insert Disc…")
        #expect(LibraryWords.title(of: .insertDisc, hasDisc: true) == "Change Disc…")
        #expect(LibraryWords.title(of: .delete, hasDisc: true) == "Delete Machine…")
    }

    // While osmatesd does not answer, the Machine menu keeps every item, disabled.
    @Test func handlersLeaveOutWhatTheAppCannotOffer() throws {
        let ubuntu = try entry("Ubuntu")
        var handlers = LibraryHandlers(offers: { action, _ in action != .openVSCode })
        let context = handlers.items(of: ubuntu, in: .libraryContextMenu).joined().map(\.action)
        #expect(context.contains(.openTerminal) && !context.contains(.openVSCode))
        #expect(context.contains(.takeControl) && !context.contains(.start))

        handlers.isAvailable = false
        #expect(handlers.items(of: ubuntu, in: .libraryContextMenu).isEmpty)
        #expect(!handlers.items(of: ubuntu, in: .machineMenu).isEmpty)
    }

    // ⌘R, ⌥⌘R, ⇧⌘R, ⌥⌘, and ⌘⌫, as the library's Machine menu had them.
    @Test func theMachineMenuKeepsItsShortcuts() {
        #expect(MachineAction.start.menuShortcut == KeyboardShortcut("r"))
        #expect(MachineAction.resume.menuShortcut == KeyboardShortcut("r"))
        #expect(
            MachineAction.startWithBasicDisplay.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .option]))
        #expect(MachineAction.startInRecovery.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .option]))
        #expect(MachineAction.shutDown.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .shift]))
        #expect(MachineAction.openSettings.menuShortcut == KeyboardShortcut(",", modifiers: [.command, .option]))
        #expect(MachineAction.delete.menuShortcut == KeyboardShortcut(.delete))
        #expect(MachineAction.pause.menuShortcut == nil)
    }

    @Test func aPairedMacSaysWhetherItAnswers() {
        let macs = LibraryFixtures.macs()
        #expect(RemoteMacWords.summary(of: macs[0]) == "3 machines")
        #expect(RemoteMacWords.summary(of: macs[1]) == "Can’t be reached")
        #expect(RemoteMacWords.cannotReach("Studio") == "Can’t Reach Studio")
        var one = macs[1]
        one.reachable = true
        #expect(RemoteMacWords.summary(of: one) == "1 machine")
    }

    // The creator's template row (ADR-0161).
    @Test func aTemplateCountsTheMachinesMadeFromIt() {
        let made = TemplateMachine.Made(id: VirtualMachineID(), name: "web", current: true)
        var template = TemplateMachine(
            id: VirtualMachineID(), name: "base", operatingSystem: .linux, engine: .virtualization,
            since: .now, diskSize: 64 << 30)
        let system = LibraryWords.system(.linux)
        let disk = Formats.size(64 << 30)
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk")
        template.machines = [made]
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk, 1 machine made from it")
        template.machines = [made, made]
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk, 2 machines made from it")
    }

    // What a Linux machine's engine changes, as the creator, the info inspector and Settings say it (ADR-0187).
    @Test func anEngineNoteSaysWhatTheChoiceChanges() {
        let devices = ["the Mac’s battery", "back and forward mouse buttons", "sound", "a camera", "a security key"]
            .formatted(.list(type: .and))
        let settings = ["Rosetta", "Secure Boot"].formatted(.list(type: .and))
        let engine = EngineFacts(engine: .hypervisor, system: .linux).distinguishing(for: .linux)
        #expect(LibraryWords.engineNote(engine) == "With \(devices). Without \(settings).")
        let server = EngineFacts(engine: .virtualization, system: .linux, settingsOn: [])
        #expect(LibraryWords.engineNote(server.distinguishing(for: .linux)) == "Without \(devices).")
        let mac = EngineFacts(engine: .virtualization, system: .macOS)
        let macHas = ["sound", "snapshots with memory and suspend"].formatted(.list(type: .and))
        #expect(LibraryWords.engineNote(mac) == "With \(macHas).")
        #expect(LibraryWords.engineNote(mac.distinguishing(for: .macOS)) == nil)
    }

    // Of two drives with one name, the one the machine is on is told by its UUID.
    @Test func theVolumeItIsOnIsToldByItsUUID() {
        var entry = LibraryFixtures.movable(.linux)
        entry.volume = "Samsung T7"
        entry.volumeID = "drive"
        let twin = MachineVolume(id: "twin", name: "Samsung T7")

        #expect(MoveMachineSheet.isCurrent(LibraryFixtures.volumes[1], of: entry))
        #expect(!MoveMachineSheet.isCurrent(twin, of: entry) && MoveMachineSheet.takes(twin, from: entry))
    }
}
