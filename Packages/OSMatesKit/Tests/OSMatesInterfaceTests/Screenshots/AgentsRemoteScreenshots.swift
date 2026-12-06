import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Settings > Agents and Settings > Remote with their sheets, over fakes. A sheet's presentation, the context menus and
// the confirmation dialogs do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct AgentsRemoteScreenshots {
    let screenshots = Screenshots()

    // MARK: - Agents

    @Test func agents() async throws {
        for (state, apps, canRegister) in [
            ("installed", AgentAppsFixtures.installed, true), ("not-installed", AgentAppsFixtures.notInstalled, true),
            ("unknown", AgentAppsFixtures.unknown, true), ("disk-image", AgentAppsFixtures.installed, false),
            ("mixed-files", AgentAppsFixtures.mixed, true),
        ] {
            let fixture = try await AgentAppsFixtures(apps: apps, canRegister: canRegister)
            try await shootPane(fixture.pane(), "settings-agents", state)
        }
    }

    @Test func connectSheet() async throws {
        for (state, app, action) in [
            ("connect", "cursor", AgentAppsModel.Action.connect), ("change", "claude-code", .change),
            ("disconnect", "claude-code", .disconnect), ("missing-command", "missing", .connect),
            ("commands", "commands", .connect),
        ] {
            let fixture = try await AgentAppsFixtures(apps: AgentAppsFixtures.installed + AgentAppsFixtures.planOnly)
            let model = fixture.model
            let chosen = try #require(model.apps.first { $0.id == app })
            switch action {
            case .connect: await model.connect(chosen)
            case .change: await model.change(chosen)
            case .disconnect: await model.disconnect(chosen)
            }
            if action == .change {
                await model.choose(.readOnly)
            }
            try #require(model.sheet?.phase == .ready)
            try await shootSheet(
                fixture.sheet(), "connect-sheet", state, ideal: ConnectSheet.idealWidth,
                smallest: ConnectSheet.minimumWidth)
        }
    }

    // MARK: - Remote

    @Test func remote() async throws {
        for (state, fixture) in [
            ("off", try await RemoteFixtures()),
            ("on", try await RemoteFixtures(local: true, network: true, tokens: true)),
            ("paired-macs", try await RemoteFixtures(local: true, network: true, tokens: true, paired: true)),
            ("key-problem", try await RemoteFixtures(network: true, key: .needsPermission)),
        ] {
            await fixture.settings.reload()
            try await shootPane(fixture.pane(), "settings-remote", state)
        }
        // osmatesd didn't answer, above what the pane last knew.
        let failed = try await RemoteFixtures()
        await failed.service.failing(.remoteUnavailable("osmatesd didn’t answer"))
        await failed.settings.reload()
        try await shootPane(failed.pane(), "settings-remote", "load-failed")
    }

    // A managed Mac: each part the organization turned off is off and dimmed, with its footer (ADR-0195).
    @Test func remoteManaged() async throws {
        let fixture = try await RemoteFixtures(local: true, network: true, tokens: true)
        let policy = ManagedPolicyModel(
            source: FakeManagedPolicySource(
                ManagedPolicy(remoteLocal: false, remoteNetwork: false, remoteTailnet: false)))
        await policy.refresh()
        await fixture.settings.reload()
        try await shootPane(fixture.pane().environment(policy), "settings-remote", "managed")
    }

    // The before images are main's sheet, 440 points wide at both sizes, its form without a name.
    @Test func newTokenSheet() async throws {
        let fixture = try await RemoteFixtures(local: true)
        try await shootSheet(
            fixture.tokenSheet(name: "scripts"), "new-token-sheet", "form", ideal: NewTokenSheet.idealWidth,
            smallest: NewTokenSheet.minimumWidth)
        try #require(await fixture.settings.createToken(named: "scripts", profile: .operator, days: nil))
        try await shootSheet(
            fixture.tokenSheet(), "new-token-sheet", "made", ideal: NewTokenSheet.idealWidth,
            smallest: NewTokenSheet.minimumWidth)
    }

    @Test func pairingSheet() async throws {
        let fixture = try await RemoteFixtures(network: true)
        let pairing = fixture.pairing
        await pairing.openWindow()
        try await shootSheet(
            fixture.pairingSheet(), "pairing-sheet", "waiting", ideal: PairingSheet.idealWidth,
            smallest: PairingSheet.minimumWidth)
        await fixture.devices.asked(by: "Mac mini", fingerprint: RemoteFixtures.miniKey, code: "042917")
        try await eventually(timeout: .seconds(10)) { if case .asking? = pairing.host { true } else { false } }
        try await shootSheet(
            fixture.pairingSheet(), "pairing-sheet", "asking", ideal: PairingSheet.idealWidth,
            smallest: PairingSheet.minimumWidth)
        await pairing.type("000000")
        try await shootSheet(
            fixture.pairingSheet(), "pairing-sheet", "wrong-code", ideal: PairingSheet.idealWidth,
            smallest: PairingSheet.minimumWidth)
        await pairing.type("042917")
        try await shootSheet(
            fixture.pairingSheet(), "pairing-sheet", "paired", ideal: PairingSheet.idealWidth,
            smallest: PairingSheet.minimumWidth)
        await pairing.closeWindow()

        let ended = try await RemoteFixtures(network: true)
        await ended.pairing.openWindow()
        await ended.pairing.type("123456")
        try await shootSheet(
            ended.pairingSheet(), "pairing-sheet", "ended", ideal: PairingSheet.idealWidth,
            smallest: PairingSheet.minimumWidth)
        await ended.pairing.closeWindow()
    }

    @Test func connectToMacSheet() async throws {
        let fixture = try await RemoteFixtures()
        try await shootSheet(
            fixture.connectSheet(announcing: []), "connect-to-mac-sheet", "looking",
            ideal: ConnectToMacSheet.idealWidth, smallest: ConnectToMacSheet.minimumWidth)
        try await shootSheet(
            fixture.connectSheet(), "connect-to-mac-sheet", "choose", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)

        let channel = FakeLineChannel()
        let joining = try await RemoteFixtures(channel: channel)
        let pairing = joining.pairing
        let started = Task { await pairing.join("studio.local") }
        try await eventually(timeout: .seconds(10)) { pairing.joining == .connecting }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "connecting", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        await started.value
        channel.deliver(
            DeviceFrames.encode(PairingProgress.code("042917", host: "Studio", fingerprint: RemoteFixtures.studioKey)))
        try await eventually(timeout: .seconds(10)) { if case .code? = pairing.joining { true } else { false } }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "code", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        channel.deliver(DeviceFrames.encode(PairingProgress.hostPaired(host: "Studio", as: "Mac mini")))
        try await eventually(timeout: .seconds(10)) { if case .confirm? = pairing.joining { true } else { false } }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "confirm", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        channel.deliver(DeviceFrames.encode(PairingProgress.kept(RemoteFixtures.studio)))
        try await eventually(timeout: .seconds(10)) { if case .kept? = pairing.joining { true } else { false } }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "kept", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        pairing.leave()

        let failing = try await RemoteFixtures(refusing: true)
        await failing.pairing.join("studio.local")
        try await shootSheet(
            failing.connectSheet(), "connect-to-mac-sheet", "failed", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
    }

    // A cloud client waiting for the person's approval on this Mac (ADR-0194).
    @Test func cloudConsent() async throws {
        for (state, localhost, others) in [("asks", false, 0), ("localhost-others", true, 2)] {
            let consent = CloudConsent(
                client: CloudClientFacts(
                    clientID: "https://claude.ai/oauth/mcp-oauth-client-metadata", name: "Claude",
                    redirectHost: localhost ? "localhost:3000" : "claude.ai", documentHost: "claude.ai",
                    localhostOnly: localhost),
                profile: .operator, passkey: "My iPhone", requestedAt: .now, expiresAt: .now.addingTimeInterval(300))
            try await shootSheet(
                CloudConsentView(consent, others: others) { _ in }, "cloud-consent", state,
                ideal: CloudConsentView.idealSize.width, smallest: CloudConsentView.minimumSize.width)
        }
    }

    // MARK: - Shots

    // A Settings pane at its width in the window, as tall as its form.
    private func shootPane(_ view: some View, _ surface: String, _ state: String) async throws {
        let width = SettingsWindowSize.pane
        let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        let size = CGSize(width: width, height: max(height, 200))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size))
    }

    // A sheet at its ideal and smallest widths, as tall as it asks to be.
    private func shootSheet(
        _ view: some View, _ surface: String, _ state: String, ideal: CGFloat, smallest: CGFloat
    ) async throws {
        for (width, small) in [(ideal, false), (smallest, true)] {
            let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
            let size = CGSize(width: width, height: min(max(height, 160), 900))
            let shots = LibraryShots(screenshots: screenshots, surface: surface)
            try await shots.expect(view, state, small: small, size: size)
        }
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
