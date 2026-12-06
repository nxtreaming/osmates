import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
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

    @Test func panes() async throws {
        let fixture = try await SettingsWindowFixture()
        for pane in SettingsPane.allCases {
            fixture.navigation.select(pane)
            let state = Self.state(of: pane)
            try await shots.expect(fixture.view(), state, size: SettingsWindowSize.ideal)
            try await shots.expect(fixture.view(), state, small: true, size: SettingsWindowHost.shortest)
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
        try await shots.expect(view, "search-chosen", small: true, size: SettingsWindowHost.shortest)
    }

    @Test func largeSidebar() async throws {
        let fixture = try await SettingsWindowFixture()
        fixture.navigation.select(.commandLine)
        try await shots.expect(
            fixture.view().environment(\.sidebarRowSize, .large), "sidebar-large", size: SettingsWindowSize.ideal)
    }

    private static func state(of pane: SettingsPane) -> String {
        pane.rawValue.replacing(/[A-Z]/) { "-" + $0.output.lowercased() }
    }
}
