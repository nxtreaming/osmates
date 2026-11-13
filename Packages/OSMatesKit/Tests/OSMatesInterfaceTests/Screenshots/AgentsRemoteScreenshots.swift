import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Settings > Agents and Settings > Remote with their sheets, over fakes. The Settings window's toolbar tabs, a sheet's
// presentation, the context menus and the confirmation dialogs do not draw here.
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
        try await until { if case .asking? = pairing.host { true } else { false } }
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
        try await until { pairing.joining == .connecting }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "connecting", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        await started.value
        channel.deliver(
            DeviceFrames.encode(PairingProgress.code("042917", host: "Studio", fingerprint: RemoteFixtures.studioKey)))
        try await until { if case .code? = pairing.joining { true } else { false } }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "code", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        channel.deliver(DeviceFrames.encode(PairingProgress.hostPaired(host: "Studio", as: "Mac mini")))
        try await until { if case .confirm? = pairing.joining { true } else { false } }
        try await shootSheet(
            joining.connectSheet(), "connect-to-mac-sheet", "confirm", ideal: ConnectToMacSheet.idealWidth,
            smallest: ConnectToMacSheet.minimumWidth)
        channel.deliver(DeviceFrames.encode(PairingProgress.kept(RemoteFixtures.studio)))
        try await until { if case .kept? = pairing.joining { true } else { false } }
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

    // A Settings pane at the window's ideal and smallest widths, as tall as its form.
    private func shootPane(_ view: some View, _ surface: String, _ state: String) async throws {
        for (width, small) in [(SettingsPane.idealWidth, false), (SettingsPane.minimumWidth, true)] {
            let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
            let size = CGSize(width: width, height: max(height, 200))
            try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size, small: small))
        }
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

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}

// Synthetic app installations keep personal paths out of screenshots.
@MainActor
struct AgentAppsFixtures {
    static let home = "/Users/alex"

    static let installed: [AgentApp] = [
        app("claude-code", "Claude Code", .yes, .connected(.full), file: ".claude.json"),
        app("codex", "Codex", .yes, .connected(.readOnly), file: ".codex/config.toml"),
        app("cursor", "Cursor", .yes, .notConnected, file: ".cursor/mcp.json"),
        app("zed", "Zed", .yes, .connectedToAnother, file: ".config/zed/settings.json"),
        app("gemini", "Gemini CLI", .no, .notConnected, file: ".gemini/settings.json"),
        app("vscode", "VS Code", .no, .notConnected, file: "Library/Application Support/Code/User/mcp.json"),
    ]

    static let notInstalled: [AgentApp] = installed.map { found in
        app(found.id, found.name, .no, .notConnected, file: String(found.files[0].path.dropFirst(2)))
    }

    static let unknown: [AgentApp] =
        installed.filter { $0.id != "cursor" } + [
            app(
                "cursor", "Cursor", .unknown,
                .unreadable("~/.cursor/mcp.json, line 4: a value was expected after the colon."),
                file: ".cursor/mcp.json")
        ]

    static let mixed: [AgentApp] =
        installed + [
            AgentApp(
                id: "xcode", name: "Xcode", installed: .yes,
                files: [
                    file("Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude.json", .connected(.full)),
                    file("Library/Developer/Xcode/CodingAssistant/codex/config.toml", .notConnected),
                ], nextStep: .restart)
        ]

    // Apps only the Connect sheet's states use: one whose program is missing, one connected through its command.
    static let planOnly: [AgentApp] = [
        app("missing", "Claude Code", .yes, .notConnected, file: ".claude.json"),
        app("commands", "Claude Code", .yes, .notConnected, file: ".claude.json"),
    ]

    static func app(
        _ id: String, _ name: String, _ installed: AgentApp.Installed, _ state: AgentApp.State, file: String
    ) -> AgentApp {
        AgentApp(
            id: id, name: name, installed: installed, files: [Self.file(file, state)],
            locatedBy: id == "codex" ? ["CODEX_HOME"] : [], nextStep: id == "cursor" ? .restart : .newSession)
    }

    static func file(_ path: String, _ state: AgentApp.State) -> AgentApp.File {
        AgentApp.File(url: URL(filePath: "\(home)/\(path)"), path: "~/\(path)", state: state)
    }

    let model: AgentAppsModel

    init(apps: [AgentApp], canRegister: Bool = true) async throws {
        let osmates = "/Applications/OSMates.app/Contents/Helpers/osmates"
        let setup = AgentAppsSetup(
            apps: { apps },
            plan: { id, profile in Self.plan(id, profile, osmates: osmates) },
            terminalCommand: { id, profile in
                "'\(osmates)' mcp install \(id == "missing" || id == "commands" ? "claude-code" : id)"
                    + (profile == .full ? "" : " --profile \(profile.rawValue)")
            },
            canRegister: canRegister)
        model = AgentAppsModel(setup: setup)
        await model.refresh()
    }

    func pane() -> some View {
        AgentsSettingsView()
            .environment(model)
    }

    func sheet() -> some View {
        ConnectSheet()
            .environment(model)
    }

    nonisolated static func plan(_ id: String, _ profile: AgentProfile?, osmates: String) -> AgentAppPlan {
        if id == "missing" {
            return AgentAppPlan(missing: "claude")
        }
        let arguments =
            profile.map { $0 == .full ? #"["mcp"]"# : #"["mcp", "--profile", "\#($0.rawValue)"]"# } ?? #"["mcp"]"#
        if id == "commands" {
            return AgentAppPlan(
                removedFolders: ["~/.claude/plugins/cache/osmates"],
                commands: [
                    [
                        "/Users/alex/.local/bin/claude", "mcp", "add-json", "-s", "user", "osmates",
                        #"{"command":"\#(osmates)","args":\#(arguments)}"#,
                    ]
                ])
        }
        let file = id == "cursor" ? "~/.cursor/mcp.json" : "~/.claude.json"
        let lines: [AgentAppPlan.Line]
        switch (id, profile) {
        case (_, nil):
            lines = [
                AgentAppPlan.Line(.removed, #""osmates": {"#),
                AgentAppPlan.Line(.removed, #"  "command": "\#(osmates)","#),
                AgentAppPlan.Line(.removed, #"  "args": ["mcp"]"#),
                AgentAppPlan.Line(.removed, "}"),
            ]
        case ("cursor", _):
            lines = [
                AgentAppPlan.Line(.added, #""osmates": {"#),
                AgentAppPlan.Line(.added, #"  "command": "\#(osmates)","#),
                AgentAppPlan.Line(.added, #"  "args": \#(arguments)"#),
                AgentAppPlan.Line(.added, "}"),
            ]
        default:
            lines = [
                AgentAppPlan.Line(.unchanged, #""osmates": {"#),
                AgentAppPlan.Line(.unchanged, #"  "command": "\#(osmates)","#),
                AgentAppPlan.Line(.removed, #"  "args": ["mcp"]"#),
                AgentAppPlan.Line(.added, #"  "args": \#(arguments)"#),
                AgentAppPlan.Line(.unchanged, "}"),
            ]
        }
        return AgentAppPlan(
            changes: [AgentAppPlan.Change(file: file, lines: lines, backup: "\(file).osmates-backup")])
    }
}

// Settings > Remote over fakes: this Mac's key, the paired Mac mini, the Studio it reaches, and tokens named for the
// clients they are for.
@MainActor
struct RemoteFixtures {
    static let thisKey = DeviceFingerprint(spki: Data("alex's MacBook Pro".utf8))
    static let miniKey = DeviceFingerprint(spki: Data("Mac mini".utf8))
    static let studioKey = DeviceFingerprint(spki: Data("Studio".utf8))
    static let now = Date(timeIntervalSince1970: 1_793_700_000)
    static let studio = RemoteMac(
        name: "Studio", fingerprint: studioKey, address: "studio.local", pairedAt: now.addingTimeInterval(-86_400 * 3))

    let service = FakeRemoteService()
    let devices: FakeRemoteDeviceService
    let nearby = FakeNearbyMacs()
    let settings: RemoteSettingsModel
    let pairing: PairingModel
    let nearbyMacs: NearbyMacsModel
    let library: LibraryModel

    init(
        local: Bool = false, network: Bool = false, tokens: Bool = false, paired: Bool = false,
        key: DeviceKeyProblem? = nil, channel: FakeLineChannel? = nil, refusing: Bool = false
    ) async throws {
        devices = FakeRemoteDeviceService(
            devices: RemoteDevices(
                thisMac: Self.thisKey,
                paired: paired
                    ? [
                        PairedMac(
                            name: "Mac mini", fingerprint: Self.miniKey, pairedAt: Self.now.addingTimeInterval(-86_400))
                    ] : [],
                reached: paired ? [Self.studio] : []))
        if local || network {
            _ = try await service.changeRemoteSettings(RemoteSettingsChange(local: local, network: network))
            await service.helperStarted()
            await service.report(fingerprint: Self.thisKey, key: key)
        }
        if tokens {
            _ = try await service.createRemoteToken(RemoteTokenRequest(name: "scripts", profile: .operator))
            _ = try await service.createRemoteToken(RemoteTokenRequest(name: "ci", profile: .readOnly, days: 30))
        }
        settings = RemoteSettingsModel(service: service, devices: devices)
        let lines = channel ?? FakeLineChannel()
        pairing = PairingModel(service: devices) { _ in
            if refusing {
                throw ServiceError.remoteUnavailable("studio.local didn't answer on port 7331")
            }
            return lines
        }
        nearbyMacs = NearbyMacsModel(nearby: nearby)
        library = try await SettingsFixtures().library
    }

    func pane() -> some View {
        RemoteSettingsView()
            .environment(settings)
            .environment(pairing)
            .environment(library)
    }

    func tokenSheet(name: String = "") -> some View {
        NewTokenSheet(name: name)
            .environment(settings)
    }

    func pairingSheet() -> some View {
        PairingSheet()
            .environment(pairing)
    }

    func connectSheet(announcing names: [String] = ["Mac mini", "Studio"]) -> some View {
        let nearby = nearby
        return ConnectToMacSheet()
            .environment(pairing)
            .environment(nearbyMacs)
            .task {
                for _ in 0..<10 {
                    nearby.announce(names)
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
    }
}
