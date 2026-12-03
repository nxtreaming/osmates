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

// The whole Settings window's content at its first size and its shortest: each pane, the search's results, no results,
// a chosen result brought into view, and the large sidebar size. A sidebar's vibrant text draws only through
// LibraryShots' layers. The toolbar, with Back, Forward and the title, and the search field's place under it don't draw
// here; they are checked on the running app (ADR-0218).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct SettingsWindowScreenshots {
    let screenshots = Screenshots()

    private var shots: LibraryShots {
        LibraryShots(screenshots: screenshots, surface: "settings-window")
    }

    private static let shortest = CGSize(
        width: SettingsWindowSize.ideal.width, height: SettingsWindowSize.minimumHeight)

    @Test func panes() async throws {
        let fixture = try await SettingsWindowFixture()
        for pane in SettingsPane.allCases {
            fixture.navigation.select(pane)
            let state = Self.state(of: pane)
            try await shots.expect(fixture.view(), state, size: SettingsWindowSize.ideal)
            try await shots.expect(fixture.view(), state, small: true, size: Self.shortest)
        }
    }

    @Test func search() async throws {
        let fixture = try await SettingsWindowFixture()
        fixture.navigation.select(.general)
        fixture.navigation.query = "ssh"
        try await shots.expect(fixture.view(), "search-ssh", size: SettingsWindowSize.ideal)
        fixture.navigation.query = "remote"
        try await shots.expect(fixture.view(), "search-remote", size: SettingsWindowSize.ideal)
        fixture.navigation.query = "zzz"
        try await shots.expect(fixture.view(), "search-no-results", size: SettingsWindowSize.ideal)
    }

    // Each drawing chooses again: the pane takes its target once.
    @Test func chosenResult() async throws {
        let fixture = try await SettingsWindowFixture()
        let navigation = fixture.navigation
        navigation.query = "token"
        let view = fixture.view().onAppear { navigation.choose(.remoteTokens, focusing: false) }
        try await shots.expect(view, "search-chosen", size: SettingsWindowSize.ideal)
        try await shots.expect(view, "search-chosen", small: true, size: Self.shortest)
    }

    // The pane's form scrolls to a result's section once laid out, which a mark under a branch of a modifier breaks.
    @Test func aChosenResultComesIntoView() async throws {
        let fixture = try await SettingsWindowFixture()
        let navigation = fixture.navigation
        navigation.query = "token"
        try await Self.hosted(fixture.view()) { host in
            navigation.choose(.remoteTokens, focusing: false)
            try await Self.scrolled(host)
        }
        #expect(navigation.target == nil)
        #expect(navigation.selection == .item(.remoteTokens))
    }

    // Back to a result opens its pane scrolled to it again, now that the window opened and started its history.
    @Test func backBringsTheSettingIntoViewAgain() async throws {
        let fixture = try await SettingsWindowFixture()
        let navigation = fixture.navigation
        navigation.select(.general)
        navigation.query = "token"
        try await Self.hosted(fixture.view()) { host in
            navigation.choose(.remoteTokens, focusing: false)
            try await Self.scrolled(host)
            navigation.select(.privacy)
            try await eventually(timeout: .seconds(10)) {
                host.layoutSubtreeIfNeeded()
                return !Self.scrollViews(in: host).contains { $0.contentView.bounds.origin.y > 0 }
            }
            navigation.goBack()
            try await Self.scrolled(host)
        }
        #expect(navigation.pane == .remote)
        #expect(navigation.target == nil)
        #expect(navigation.canGoBack)
        #expect(navigation.canGoForward)
    }

    @Test func largeSidebar() async throws {
        let fixture = try await SettingsWindowFixture()
        fixture.navigation.select(.commandLine)
        try await shots.expect(
            fixture.view().environment(\.sidebarRowSize, .large), "sidebar-large", size: SettingsWindowSize.ideal)
    }

    private static func hosted(_ view: some View, _ body: (NSView) async throws -> Void) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: shortest), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await body(host)
    }

    private static func scrolled(_ host: NSView) async throws {
        try await eventually(timeout: .seconds(10)) {
            host.layoutSubtreeIfNeeded()
            return scrollViews(in: host).contains { $0.contentView.bounds.origin.y > 0 }
        }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private static func state(of pane: SettingsPane) -> String {
        pane.rawValue.replacing(/[A-Z]/) { "-" + $0.output.lowercased() }
    }
}

// One of every model Settings reads, over the fakes the panes' own suites use.
@MainActor
struct SettingsWindowFixture {
    let navigation: SettingsNavigation
    let settings: SettingsFixtures
    let account: AccountModel
    let agents: AgentAppsFixtures
    let remote: RemoteFixtures
    let updates = SettingsFixtures.Updates(channel: nil)
    let privacy: SettingsFixtures.Privacy

    init() async throws {
        let suite = "com.osmates.tests.settings-window.\(UUID().uuidString)"
        navigation = SettingsNavigation(defaults: try #require(UserDefaults(suiteName: suite)))
        settings = try await SettingsFixtures(commandLine: .on, ssh: true)
        await settings.commandLineModel.refresh()
        let (_, status, entitlement) = try #require(AccountFixtures.states.first { $0.0 == "pro" })
        account = await AccountFixtures.model(status, entitlement)
        agents = try await AgentAppsFixtures(apps: AgentAppsFixtures.installed)
        remote = try await RemoteFixtures(local: true, network: true, tokens: true, paired: true)
        await remote.settings.reload()
        privacy = try SettingsFixtures.Privacy(on: true)
        await privacy.model.reload()
    }

    func view() -> some View {
        SettingsWindowView(
            notificationsAreOff: false,
            licenseAgreement: URL(string: "https://osmates.com/terms") ?? URL(filePath: "/"),
            privacyPolicy: URL(string: "https://osmates.com/privacy") ?? URL(filePath: "/")
        ) {
            Button("Register") {}
        }
        .environment(navigation)
        .environment(settings.library)
        .environment(settings.registration)
        .environment(settings.commandLineModel)
        .environment(account)
        .environment(agents.model)
        .environment(remote.settings)
        .environment(remote.pairing)
        .environment(remote.nearbyMacs)
        .environment(updates.updater)
        .environment(privacy.model)
    }
}
