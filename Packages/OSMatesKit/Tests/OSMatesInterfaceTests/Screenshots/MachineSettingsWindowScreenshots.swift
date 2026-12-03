import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// A machine's whole Settings window content at its first size and its shortest: each pane of a Linux machine on Apple
// Virtualization and of a Windows machine on the engine, the search, a chosen result brought into view, the large
// sidebar size, and the states before the load. The toolbar with Back, Forward, the title and the pane under it
// doesn't draw here; it is checked on the running app (ADR-0219).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MachineSettingsWindowScreenshots {
    let screenshots = Screenshots()
    let fixtures = MachineSettingsFixtures()
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.machine-settings-window.\(UUID().uuidString)")

    private var shots: LibraryShots {
        LibraryShots(screenshots: screenshots, surface: "machine-settings-window")
    }

    private func window(_ model: MachineSettingsModel?, _ navigation: MachineSettingsNavigation?) -> some View {
        MachineSettingsView(model: model, navigation: navigation, host: MachineSettingsFixtures.host)
    }

    private func expect(_ view: some View, _ state: String) async throws {
        try await shots.expect(view, state, size: SettingsWindowSize.ideal)
        try await shots.expect(view, state, small: true, size: SettingsWindowScreenshots.shortest)
    }

    private func panes(_ machine: MachineConfiguration, _ system: String) async throws {
        let model = try await fixtures.model(machine)
        let navigation = MachineSettingsNavigation(machine: machine.id, requested: nil, memory: memory)
        for pane in MachineSettingsPane.allCases where pane.isShown(by: model) {
            navigation.select(pane)
            try await expect(window(model, navigation), "\(system)-\(pane.rawValue)")
        }
    }

    @Test func linuxPanes() async throws {
        try await panes(try await fixtures.debian(), "linux")
    }

    @Test func windowsPanes() async throws {
        let windows = try await fixtures.windows {
            $0.egress = EgressPolicy(
                mode: .allowlist, rules: [try EgressRule(transport: nil, destination: .preset(.github))])
        }
        try await fixtures.grantGitHub(to: windows)
        try await panes(windows, "windows")
    }

    @Test func search() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .hardware, memory: memory)
        for query in ["awake", "rosetta", "zzz"] {
            navigation.query = query
            try await shots.expect(window(model, navigation), "search-\(query)", size: SettingsWindowSize.ideal)
        }
    }

    // Each drawing chooses again: the pane takes its target once.
    @Test func chosenResult() async throws {
        let model = try await fixtures.model(try await fixtures.networked())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .hardware, memory: memory)
        navigation.query = "forwards"
        let view = window(model, navigation).onAppear { navigation.choose(.portForwards, focusing: false) }
        try await expect(view, "search-chosen")
    }

    // The pane's form scrolls to a result's section once laid out.
    @Test func aChosenResultComesIntoView() async throws {
        let model = try await fixtures.model(try await fixtures.networked())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .hardware, memory: memory)
        navigation.query = "forwards"
        try await SettingsWindowScreenshots.hosted(window(model, navigation)) { host in
            navigation.choose(.portForwards, focusing: false)
            try await SettingsWindowScreenshots.scrolled(host)
        }
        #expect(navigation.target == nil)
        #expect(navigation.selection == .item(.portForwards))
    }

    // "awake", then Return in the field: Power opens with Keep This Mac Awake laid out and brought into view.
    @Test func awakeOpensPowerAtTheSetting() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .hardware, memory: memory)
        navigation.query = "awake"
        let search = MachineSettingsItem.search(
            of: model, screen: MachineSettingsFixtures.screen, locale: Locale(identifier: "en_US"))
        let first = try #require(search.results(for: navigation.query).first?.items.first)
        try await SettingsWindowScreenshots.hosted(window(model, navigation)) { host in
            navigation.choose(first, focusing: true)
            try await eventually(timeout: .seconds(10)) {
                host.layoutSubtreeIfNeeded()
                return navigation.target == nil
            }
        }
        #expect(first == .keepMacAwake)
        #expect(navigation.pane == .power)
        #expect(navigation.selection == .item(.keepMacAwake))
        #expect(navigation.focusTarget == nil)
    }

    // Back to a result opens its pane scrolled to it again, now that the window opened and started its history.
    @Test func backBringsTheSettingIntoViewAgain() async throws {
        let model = try await fixtures.model(try await fixtures.networked())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .hardware, memory: memory)
        navigation.query = "forwards"
        try await SettingsWindowScreenshots.hosted(window(model, navigation)) { host in
            navigation.choose(.portForwards, focusing: false)
            try await SettingsWindowScreenshots.scrolled(host)
            navigation.select(.power)
            try await eventually(timeout: .seconds(10)) {
                host.layoutSubtreeIfNeeded()
                return !SettingsWindowScreenshots.scrollViews(in: host).contains {
                    $0.contentView.bounds.origin.y > 0
                }
            }
            navigation.goBack()
            try await SettingsWindowScreenshots.scrolled(host)
        }
        #expect(navigation.pane == .network)
        #expect(navigation.target == nil)
        #expect(navigation.canGoBack)
        #expect(navigation.canGoForward)
    }

    @Test func largeSidebar() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .snapshots, memory: memory)
        try await shots.expect(
            window(model, navigation).environment(\.sidebarRowSize, .large), "sidebar-large",
            size: SettingsWindowSize.ideal)
    }

    // osmatesd went away after the window loaded: the notice above the pane, its controls disabled.
    @Test func unreachable() async throws {
        let model = try await fixtures.model(try await fixtures.networked())
        let navigation = MachineSettingsNavigation(machine: model.machine, requested: .network, memory: memory)
        fixtures.service.statusScript = .fails(
            .serviceUnreachable("The connection to OSMates' background service was lost."))
        #expect(await !model.load())
        try await expect(window(model, navigation), "unreachable")
    }

    @Test func beforeTheLoad() async throws {
        try await expect(window(nil, nil), "loading")
        let machine = try await fixtures.debian()
        fixtures.service.statusScript = .fails(
            .serviceUnreachable("The connection to OSMates' background service was lost."))
        let model = MachineSettingsModel(machine: machine.id, service: fixtures.service, jobs: fixtures.jobs)
        #expect(await !model.load())
        try await expect(window(model, nil), "unavailable")
    }
}
