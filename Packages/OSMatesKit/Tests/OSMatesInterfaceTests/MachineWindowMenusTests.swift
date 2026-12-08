import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesInterface

// The machine window's Machine and Dock menus from the engine, Clipboard and Sound once for I/O and the toolbar, and
// Network Activity's words (ADR-0048).
@MainActor
@Suite struct MachineWindowMenusTests {
    static let library = MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false))
    static let windows = MachineTraits(engine: .hypervisor, system: .windows, origin: .library(isEphemeral: false))

    func actions(_ report: MachineReport, _ traits: MachineTraits = library) -> MachineActions {
        MachineActions(MachineCondition(report, traits: traits))
    }

    func menu(_ placement: ActionPlacement, _ report: MachineReport, _ traits: MachineTraits = library) -> NSMenu {
        let menu = NSMenu()
        MachineMenus.fill(menu, from: actions(report, traits), placement: placement, target: nil)
        return menu
    }

    func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
    }

    func item(_ title: String, in menu: NSMenu) throws -> NSMenuItem {
        try #require(menu.items.first { $0.title == title }, "\(title)")
    }

    @Test func theMachineMenuIsTheEnginesInItsGroups() {
        #expect(
            titles(menu(.machineWindowMenu, MachineReport(state: .running))) == [
                "Pause", "Suspend", "Shut Down", "Restart", "Force Stop…", "-", "Take Snapshot…", "Show Snapshots", "-",
                "Machine Settings…", "Isolate…", "-", "Show in Library", "Show Agent Activity", "Show Recordings",
                "Ask Your Agent",
                "-",
                "Take Control", "Resume Agent", "End Agent Session", "Undo Agent Session…",
            ])
        let actions = menu(.machineWindowMenu, MachineReport(state: .running)).items.compactMap(MachineMenus.action)
        #expect(!actions.contains(.insertDisc) && !actions.contains(.ejectDisc), "discs are I/O's")
    }

    // ⌘R is Start or Resume and never Pause, ⇧⌘R Shut Down and ⌥⌘, Machine Settings….
    @Test func theMachineMenuKeepsItsKeys() throws {
        let running = menu(.machineWindowMenu, MachineReport(state: .running))
        #expect(try item("Pause", in: running).keyEquivalent == "")
        #expect(try item("Shut Down", in: running).keyEquivalent == "r")
        #expect(try item("Shut Down", in: running).keyEquivalentModifierMask == [.command, .shift])
        #expect(try item("Machine Settings…", in: running).keyEquivalent == ",")
        #expect(try item("Machine Settings…", in: running).keyEquivalentModifierMask == [.command, .option])
        for report in [MachineReport(state: .stopped), MachineReport(state: .paused, pauseReason: .person)] {
            let first = try #require(menu(.machineWindowMenu, report).items.first)
            #expect(first.keyEquivalent == "r" && first.keyEquivalentModifierMask == [.command], "\(report.state)")
        }
        #expect(
            menu(.machineWindowMenu, MachineReport(state: .paused, pauseReason: .person)).items.first?.title == "Resume"
        )
    }

    // Start with Basic Display is Start's Option alternate for a Windows machine on the engine (ADR-0114).
    @Test func basicDisplayIsStartsOptionAlternate() throws {
        let menu = menu(.machineWindowMenu, MachineReport(state: .stopped), Self.windows)
        let alternate = try item("Start with Basic Display", in: menu)
        #expect(alternate.isAlternate)
        #expect(alternate.keyEquivalent == "r" && alternate.keyEquivalentModifierMask == [.command, .option])
        #expect(menu.index(of: alternate) == 1)
        #expect(self.menu(.machineWindowMenu, MachineReport(state: .running), Self.windows).items[1].title == "Suspend")
    }

    // A suspended machine's Dock menu says Resume, as its toolbar does; the Dock shows no keys.
    @Test func theDockMenuSaysWhatTheToolbarSays() {
        let suspended = menu(.dockMenu, MachineReport(state: .suspended))
        #expect(titles(suspended) == ["Resume", "Suspend", "Shut Down", "Take Snapshot…"])
        #expect(suspended.items.allSatisfy { $0.keyEquivalent.isEmpty })
        #expect(titles(menu(.dockMenu, MachineReport(state: .running))).first == "Pause")
        #expect(titles(menu(.dockMenu, MachineReport(state: .stopped))).first == "Start")
    }

    @Test func eachItemNamesItsAction() {
        let item = MachineMenus.item(.showInLibrary, target: nil)
        #expect(MachineMenus.action(of: item) == .showInLibrary)
        #expect(item.action == #selector(MachineMenuActions.performMachineAction(_:)))
        #expect(item.toolTip == MachineAction.showInLibrary.help)
    }

    // MARK: - Clipboard

    static let carry = ClipboardTransfer(
        direction: .toMac, parts: [.text, .image], bytes: 2048,
        leftOut: [ClipboardLeftOut(.files, "Too large to copy.")],
        date: Date(timeIntervalSince1970: 1_793_973_720))

    // The choices are on while the machine runs or is paused, in I/O and the toolbar alike.
    @Test func clipboardChoicesFollowTheMachine() {
        let status = ClipboardStatus(sharing: .both, channel: .ready(user: "alex"))
        for (state, enabled) in [
            (VirtualMachineState.running, true), (.paused, true), (.stopped, false), (.suspended, false),
        ] {
            let menu = NSMenu()
            MachineMenus.fillClipboard(
                menu, status: status, canChoose: actions(MachineReport(state: state)).canChooseClipboard, target: nil)
            let choices = menu.items.prefix(4)
            #expect(choices.map(\.title) == ["Off", "Mac to Machine", "Machine to Mac", "Both Ways"])
            #expect(choices.allSatisfy { $0.isEnabled == enabled }, "\(state)")
            #expect(choices.map(\.state) == [.off, .off, .off, .on])
        }
    }

    // What the channel does under Status, and what it last carried and left out under Last Copy.
    @Test func clipboardSaysItsStatusAndLastCopy() throws {
        var status = ClipboardStatus(sharing: .toMac, channel: .ready(user: "alex"))
        status.lastCarry = Self.carry
        let menu = NSMenu()
        MachineMenus.fillClipboard(menu, status: status, canChoose: true, target: nil)

        let headers = menu.items.filter(\.isSectionHeader).map(\.title)
        #expect(headers == ["Status", "Last Copy"])
        let lines = menu.items.filter { $0.action == nil && !$0.isSectionHeader && !$0.isSeparatorItem }
        #expect(lines.allSatisfy { !$0.isEnabled })
        #expect(lines.first?.title == "Ready for alex")
        #expect(lines.dropFirst().first?.title.hasPrefix("Text and image, to the Mac, ") == true)
        #expect(lines.last?.title == "Left out: files. Too large to copy.")
    }

    // An agent sandbox's clipboard stays off, and the menu says why (ADR-0082 point 12).
    @Test func aSandboxOffersOnlyAClipboardThatIsOff() {
        let menu = NSMenu()
        MachineMenus.fillClipboard(
            menu, status: ClipboardStatus(sharing: .off, channel: .off), canChoose: true, isAgentSandbox: true,
            target: nil)
        let choices = menu.items.prefix(4)
        #expect(choices.map(\.isEnabled) == [true, false, false, false])
        #expect(
            menu.items[4].title == "An agent sandbox shares no clipboard with this Mac." && !menu.items[4].isEnabled)
    }

    @Test func clipboardWithoutAReportOffersNothing() {
        let menu = NSMenu()
        MachineMenus.fillClipboard(menu, status: nil, canChoose: true, target: nil)
        #expect(menu.items.count == 4)
        #expect(menu.items.allSatisfy { !$0.isEnabled && $0.state == .off })
        let item = menu.items[2]
        #expect(MachineMenus.clipboardChoice(of: item) == .toMac)
    }

    // MARK: - Sound

    @Test func soundChecksItsSwitchesAndSaysWhatTheMacDoes() throws {
        let report = SoundReport(
            settings: SoundSettings(muted: false, microphone: true), microphone: .live, output: "MacBook Speakers",
            input: "MacBook Microphone")
        let menu = NSMenu()
        MachineMenus.fillSound(menu, report: report, changes: true, target: nil)

        let mute = try item("Mute", in: menu)
        let microphone = try item("Microphone", in: menu)
        #expect(mute.state == .off && microphone.state == .on)
        #expect(mute.isEnabled && microphone.isEnabled)
        #expect(menu.items.filter(\.isSectionHeader).map(\.title) == ["Status"])
        #expect(menu.items.last?.title == "The machine hears MacBook Microphone")
    }

    // Where osmatesd takes no change, as for a spec file's machine on Virtualization.framework, the switches only show.
    @Test func soundThatDoesNotChangeOnlyShows() throws {
        let menu = NSMenu()
        MachineMenus.fillSound(
            menu, report: SoundReport(settings: .quiet, microphone: .off), changes: false, target: nil)
        #expect(!(try item("Mute", in: menu)).isEnabled)
        #expect(try item("Mute", in: menu).state == .on)
        let empty = NSMenu()
        MachineMenus.fillSound(empty, report: nil, changes: true, target: nil)
        #expect(empty.items.count == 2 && empty.items.allSatisfy { !$0.isEnabled })
    }

    // MARK: - USB devices (ADR-0191)

    // Each given device, checked while attached; a refused one off with its reason; the pointer to macOS's menu.
    @Test func usbListsTheGivenDevicesAndPointsToTheMenu() throws {
        let menu = NSMenu()
        let listing = USBDeviceListing(
            machine: "ubuntu", availability: .ready,
            devices: [
                USBDeviceEntry(device: FakeUSBDevices.flashDrive(), attached: true, remembered: true),
                USBDeviceEntry(device: FakeUSBDevices.webcam()),
                USBDeviceEntry(
                    device: FakeUSBDevices.ethernetAdapter(), refusal: .networkClass(.vendorSpecific, sandbox: true)),
            ])
        MachineMenus.fillUSB(menu, listing: listing, target: nil)

        let drive = try item("Ultra", in: menu)
        #expect(drive.state == .on && drive.isEnabled)
        #expect(MachineMenus.usbDevice(of: drive) == 1)
        let webcam = try item("HD Pro Webcam C920", in: menu)
        #expect(webcam.state == .off && webcam.isEnabled && webcam.subtitle == USBWarning.isochronous.sentence)
        let adapter = try item("USB 10/100/1000 LAN", in: menu)
        #expect(!adapter.isEnabled && adapter.subtitle?.contains("agent sandbox") == true)
        #expect(menu.items.last?.title == "USB Settings…")

        let empty = NSMenu()
        MachineMenus.fillUSB(empty, listing: USBDeviceListing(machine: "ubuntu", availability: .ready), target: nil)
        #expect(empty.items.first?.title.contains("Virtual Machine Accessories") == true)
        #expect(empty.items.first?.isEnabled == false)
        let stopped = NSMenu()
        MachineMenus.fillUSB(stopped, listing: nil, target: nil)
        #expect(stopped.items.contains { $0.title.contains("Virtual Machine Accessories") })
    }

    // MARK: - Network Activity

    @Test func allowSaysWhatTheRuleLetsThrough() throws {
        let name = try EgressRule(destination: .name(DomainPattern("example.com")))
        #expect(NetworkActivityWords.allowQuestion(name) == "Allow TCP 80 and 443 to example.com?")
        let flow = try EgressRule(
            transport: .tcp, destination: .name(DomainPattern("cdn.example.net")), ports: [try #require(PortRange(443))]
        )
        #expect(NetworkActivityWords.allowQuestion(flow) == "Allow TCP 443 to cdn.example.net?")
        let host = try EgressRule(transport: .tcp, destination: .host, ports: [try #require(PortRange(8080))])
        #expect(NetworkActivityWords.allowQuestion(host) == "Allow TCP 8080 to this Mac?")
        let address = try #require(IPAddress("203.0.113.9"))
        let udp = try EgressRule(
            transport: .udp, destination: .addresses(try #require(IPRange(address: address, prefixLength: 32))),
            ports: [try #require(PortRange(123))])
        #expect(NetworkActivityWords.allowQuestion(udp) == "Allow UDP 123 to 203.0.113.9?")
    }

    // A record without a decision is Unknown, never Allowed.
    @Test func eachResultHasItsWordAndSymbol() {
        let results: [NetworkActivityModel.Result] = [.allowed, .refused, .unknown]
        #expect(results.map(NetworkActivityWords.result) == ["Allowed", "Refused", "Unknown"])
        #expect(Set(results.map(NetworkActivityWords.symbol)).count == 3)
        #expect(EgressReason.allCases.allSatisfy { !NetworkActivityWords.reason($0).isEmpty })
    }
}
