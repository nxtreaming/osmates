import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The Network, Sharing, Snapshots and Agents panes alone, stopped and running; Add Destination, New Network and the two
// questions as their content draws. A sheet's buttons are its presentation's, which does not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineSettingsNetworkScreenshots {
    let screenshots = Screenshots()
    let fixtures = MachineSettingsFixtures()
    var control: FakeMachineControl { fixtures.control }
    var supervisor: VirtualMachineSupervisor { fixtures.supervisor }

    func shoot(_ model: MachineSettingsModel, _ pane: MachineSettingsPane, _ state: String) async throws {
        try await MachineSettingsFixtures.shoot(
            MachineSettingsFixtures.pane(pane, of: model), pane, state, in: screenshots)
    }

    static let panes: [MachineSettingsPane] = [.network, .sharing, .snapshots, .agents]

    func panes(_ machine: MachineConfiguration, _ panes: [MachineSettingsPane]) async throws {
        try await fixtures.history(of: machine)
        for pane in panes {
            try await shoot(try await fixtures.model(machine), pane, "stopped")
        }
        try await fixtures.run(machine)
        for pane in panes {
            try await shoot(try await fixtures.model(machine), pane, "running")
        }
    }

    // On the engine, sharing the clipboard both ways.
    func windows() async throws -> MachineConfiguration {
        try await fixtures.windows { machine in
            machine.clipboard = .both
            machine.shares = [SharedFolder(name: "src", folder: URL(filePath: "/Users/alex/src"), readOnly: false)]
        }
    }

    @Test func linuxPanes() async throws {
        try await panes(try await fixtures.networked(), Self.panes)
    }

    @Test func windowsSharing() async throws {
        let windows = try await windows()
        try await shoot(try await fixtures.model(windows), .sharing, "windows-stopped")
        try await fixtures.run(windows)
        try await shoot(try await fixtures.model(windows), .sharing, "windows-running")
    }

    // A Windows agent sandbox: the clipboard, shares and Open off (ADR-0082 point 12).
    @Test func agentSandbox() async throws {
        _ = try await windows()
        let sandbox = try await supervisor.cloneMachine(
            CloneRequest(source: "windows", name: "windows-sandbox", preset: .agentSandbox))
        try await fixtures.run(sandbox)
        for pane in [MachineSettingsPane.sharing, .network] {
            try await shoot(try await fixtures.model(sandbox), pane, "agent-sandbox")
        }
    }

    static let sheet = CGSize(width: 460, height: 200)
    static let narrowSheet = CGSize(width: 360, height: 200)

    func shootSheet(_ view: some View, _ surface: String, _ state: String) async throws {
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.sheet))
        try expectDrawn(
            await screenshots.shoot(view, surface: surface, state: state, size: Self.narrowSheet, small: true))
    }

    @Test func addDestination() async throws {
        let model = try await fixtures.model(try await fixtures.networked())
        try await shootSheet(AddDestinationSheet(model: model), "add-destination", "empty")
        try await shootSheet(
            AddDestinationSheet(model: model, text: "tcp registry.example.com:5000"), "add-destination", "typed")
        try await shootSheet(AddDestinationSheet(model: model, text: "example.com:99999"), "add-destination", "refused")
        try await shootSheet(AddDestinationSheet(model: model, text: "example.com"), "add-destination", "allowed")
    }

    // A name other machines use with the other kind says so.
    @Test func newNetwork() async throws {
        let web = try await supervisor.createMachine(
            MachineRequest(
                name: "fedora", image: "debian-13", cpuCount: 2, memorySize: 2 * MachineSettingsFixtures.gib,
                diskSize: 32 * MachineSettingsFixtures.gib))
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: web.name)
        let model = try await fixtures.model(try await fixtures.networked())
        try await shootSheet(NewNetworkSheet(model: model, mode: .shared), "new-network", "empty")
        try await shootSheet(NewNetworkSheet(model: model, mode: .shared, text: "lab"), "new-network", "taken")
    }

    // SwiftUI's alert on the Mac is an NSAlert: one with the same words draws as the question does.
    @Test func restartQuestion() async throws {
        let machine = try await fixtures.networked()
        try await fixtures.run(machine)
        let model = try await fixtures.model(machine)
        let words = ConfirmationWords.networkRestart(machine: model.name)
        try await shootAlert(
            (words.title, words.message, [words.action, words.alternative ?? "", "Cancel"]),
            surface: "restart-question",
            state: "running")
    }

    // The question a lower keep asks, whose answer sends only the keep.
    @Test func keepQuestion() async throws {
        let machine = try await fixtures.networked()
        try await fixtures.history(of: machine)
        let model = try await fixtures.model(machine)
        await model.setKeep(1)
        let confirmation = try #require(model.keepConfirmation)
        try await shootAlert(
            (
                MachineSettingsWords.keepQuestion(confirmation.keep),
                MachineSettingsWords.keepConsequence(deletes: confirmation.deletes, of: model.name),
                ["Delete Snapshots", "Cancel"]
            ), surface: "keep-question", state: "lower")
    }

    // A running machine whose run limits its network shows the presets and the rules, and
    // recordings that could not be read say so.
    @Test func runningStates() async throws {
        let machine = try await fixtures.networked()
        try await fixtures.run(machine)
        control.egressRun = EgressStatus(
            policy: machine.egress ?? .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let network = try await fixtures.model(machine)
        network.ruleSelection = [try EgressRule("example.com")]
        try await shoot(network, .network, "running-allowlist")
        fixtures.recordings.failListing("The recordings folder can’t be read.")
        let agents = try await fixtures.model(machine)
        await agents.refreshRecordings()
        try await shoot(agents, .agents, "recordings-unreadable")
        fixtures.recordings.failListing(nil)
    }

    func shootAlert(
        _ words: (title: String, message: String, buttons: [String]), surface: String, state: String
    ) async throws {
        var size = CGSize.zero
        let view: @MainActor () -> NSView = {
            let alert = NSAlert()
            alert.messageText = words.title
            alert.informativeText = words.message
            for button in words.buttons {
                alert.addButton(withTitle: button)
            }
            alert.layout()
            let content = alert.window.contentView ?? NSView()
            size = content.frame.size
            content.removeFromSuperview()
            return content
        }
        _ = view()
        let shots = try await screenshots.shoot(view, surface: surface, state: state, size: size)
        try expectDrawn(shots)
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}
