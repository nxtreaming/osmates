import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The search's index against what each pane draws, in every state the panes' screenshot fixtures make (ADR-0217):
// every item a pane reports is in its index and every index entry is reported, so an entry with no setting fails; an
// audit style fails a toggle, picker or labeled row outside an item, so a setting with no entry fails. The
// accessibility tree can't stand in: it is empty off screen without a client.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct SettingsIndexTests {
    @Test func general() async throws {
        var states: [AnyView] = []
        for status in [LaunchAgentStatus.enabled, .notRegistered, .requiresApproval] {
            states.append(AnyView(try await SettingsFixtures(service: status).general()))
        }
        let fixture = try await SettingsFixtures()
        states.append(AnyView(fixture.general(showsDetails: true)))
        states.append(AnyView(fixture.general(notificationsAreOff: true)))
        try await expectIndexed(.general, states)
    }

    @Test func account() async throws {
        var states: [AnyView] = []
        for entitlement in [Entitlement.free(.builtFromSource), .beta] {
            let account = AccountModel(source: FakeEditionSource(entitlement))
            await account.refresh()
            states.append(AnyView(AppSettingsScreenshots.account(account)))
        }
        for (_, status, entitlement) in AccountFixtures.states {
            let account = await AccountFixtures.model(status, entitlement)
            states.append(AnyView(AppSettingsScreenshots.account(account)))
        }
        try await expectIndexed(.account, states)
    }

    @Test func agents() async throws {
        var states: [AnyView] = []
        for (apps, canRegister) in [
            (AgentAppsFixtures.installed, true), (AgentAppsFixtures.notInstalled, true),
            (AgentAppsFixtures.unknown, true), (AgentAppsFixtures.installed, false), (AgentAppsFixtures.mixed, true),
        ] {
            states.append(AnyView(try await AgentAppsFixtures(apps: apps, canRegister: canRegister).pane()))
        }
        try await expectIndexed(.agents, states)
    }

    @Test func commandLine() async throws {
        var states: [AnyView] = []
        let shapes: [(SettingsFixtures.CommandLine, Bool, [String])] = [
            (.off, false, []), (.on, true, []), (.homebrew, false, []), (.byHand, false, []),
            (.readOnlyFile, false, []), (.off, true, ["fedora*"]),
        ]
        for (shape, ssh, patterns) in shapes {
            let fixture = try await SettingsFixtures(commandLine: shape, ssh: ssh, patterns: patterns)
            await fixture.commandLineModel.refresh()
            if shape == .readOnlyFile {
                await fixture.commandLineModel.setPathOn(true)
            }
            states.append(AnyView(fixture.commandLineView()))
        }
        try await expectIndexed(.commandLine, states)
    }

    @Test func remote() async throws {
        var states: [AnyView] = []
        for fixture in [
            try await RemoteFixtures(), try await RemoteFixtures(local: true, network: true, tokens: true),
            try await RemoteFixtures(local: true, network: true, tokens: true, paired: true),
            try await RemoteFixtures(network: true, key: .needsPermission),
        ] {
            await fixture.settings.reload()
            states.append(AnyView(fixture.pane()))
        }
        let failed = try await RemoteFixtures()
        await failed.service.failing(.remoteUnavailable("osmatesd didn’t answer"))
        await failed.settings.reload()
        states.append(AnyView(failed.pane()))
        let managed = try await RemoteFixtures(local: true, network: true, tokens: true)
        let policy = ManagedPolicyModel(
            source: FakeManagedPolicySource(
                ManagedPolicy(remoteLocal: false, remoteNetwork: false, remoteTailnet: false)))
        await policy.refresh()
        await managed.settings.reload()
        states.append(AnyView(managed.pane().environment(policy)))
        try await expectIndexed(.remote, states)
    }

    @Test func storage() async throws {
        try await expectIndexed(
            .storage,
            [
                AnyView(try await SettingsFixtures().storage()),
                AnyView(try await SettingsFixtures(imageCacheAttached: false).storage()),
            ])
    }

    @Test func updates() async throws {
        try await expectIndexed(
            .updates,
            [
                AnyView(SettingsFixtures.Updates(channel: nil).view()),
                AnyView(SettingsFixtures.Updates(channel: "beta").view()),
                AnyView(SettingsFixtures.Updates(channel: nil, sparkle: false).view()),
                AnyView(try await SettingsFixtures.Updates.pastTheYear()),
            ])
    }

    @Test func privacy() async throws {
        var states: [AnyView] = []
        for fixture in [
            try SettingsFixtures.Privacy(), try SettingsFixtures.Privacy(on: true, waiting: .notTaken),
            try SettingsFixtures.Privacy(available: false), try SettingsFixtures.Privacy(on: true, managed: true),
        ] {
            await fixture.model.reload()
            states.append(AnyView(fixture.view()))
        }
        try await expectIndexed(.privacy, states)
    }

    private func expectIndexed(
        _ pane: SettingsPane, _ states: [AnyView], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var reported: Set<SettingsItem> = []
        for (index, state) in states.enumerated() {
            let report = await IndexReport.drawn(state)
            reported.formUnion(report.items)
            let outside = report.findings.filter { $0.item == nil }
            #expect(
                outside.isEmpty, "\(pane) state \(index): \(outside.count) settings in no item",
                sourceLocation: sourceLocation)
            let toggles = Dictionary(grouping: report.findings.filter { $0.kind == .toggle }.compactMap(\.item)) { $0 }
            let shared = toggles.filter { $0.value.count > 1 }.keys
            #expect(
                shared.isEmpty, "\(pane) state \(index): \(shared) cover more than one toggle",
                sourceLocation: sourceLocation)
            #expect(!report.findings.isEmpty, "\(pane) state \(index) drew no setting", sourceLocation: sourceLocation)
        }
        #expect(reported == Set(SettingsItem.allCases.filter { $0.pane == pane }), sourceLocation: sourceLocation)
    }
}

private struct AuditFinding: Equatable, Sendable {
    enum Kind: Sendable {
        case toggle, labeledRow
    }

    let kind: Kind
    let item: SettingsItem?
}

private struct AuditKey: PreferenceKey {
    static let defaultValue: [AuditFinding] = []

    static func reduce(value: inout [AuditFinding], nextValue: () -> [AuditFinding]) {
        value += nextValue()
    }
}

// Toggle and LabeledContent draw as the next style would; pickers and value rows come through LabeledContent.
private struct AuditToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        AuditedToggle(configuration: configuration)
    }

    private struct AuditedToggle: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.settingsItem) private var item

        var body: some View {
            Toggle(configuration)
                .preference(key: AuditKey.self, value: [AuditFinding(kind: .toggle, item: item)])
        }
    }
}

private struct AuditLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        AuditedRow(configuration: configuration)
    }

    private struct AuditedRow: View {
        let configuration: LabeledContentStyleConfiguration
        @Environment(\.settingsItem) private var item

        var body: some View {
            LabeledContent(configuration)
                .preference(key: AuditKey.self, value: [AuditFinding(kind: .labeledRow, item: item)])
        }
    }
}

@MainActor
private final class IndexReport {
    var items: Set<SettingsItem> = []
    var findings: [AuditFinding] = []

    // At the pane's full height, so that every row is laid out.
    static func drawn(_ pane: AnyView) async -> IndexReport {
        let report = IndexReport()
        let audited =
            pane
            .toggleStyle(AuditToggleStyle())
            .labeledContentStyle(AuditLabeledContentStyle())
            .onPreferenceChange(SettingsItemsKey.self) { items in MainActor.assumeIsolated { report.items = items } }
            .onPreferenceChange(AuditKey.self) { found in MainActor.assumeIsolated { report.findings = found } }
        let width = SettingsWindowSize.pane
        let height = NSHostingView(rootView: pane.frame(width: width)).fittingSize.height
        let host = NSHostingView(rootView: audited)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: max(height, 400)), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<15 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(30))
        }
        window.contentView = nil
        window.close()
        return report
    }
}
