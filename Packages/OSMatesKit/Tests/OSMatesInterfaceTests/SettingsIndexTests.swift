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
// audit style fails a toggle, picker or labeled row outside an item, so a setting with no entry fails.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct SettingsIndexTests {
    @Test func general() async throws {
        var states: [AnyView] = []
        for status in [LaunchAgentStatus.enabled, .notRegistered, .requiresApproval] {
            states.append(AnyView(try await SettingsFixtures(service: status).general()))
        }
        states.append(AnyView(try await SettingsFixtures(answers: false).general()))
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
            let report = try await IndexReport<SettingsItem>.drawn(state)
            reported.formUnion(report.items)
            #expect(
                report.outside.isEmpty, "\(pane) state \(index): \(report.outside.count) settings in no item",
                sourceLocation: sourceLocation)
            #expect(
                report.sharedToggles.isEmpty,
                "\(pane) state \(index): \(report.sharedToggles) cover more than one toggle",
                sourceLocation: sourceLocation)
            #expect(!report.findings.isEmpty, "\(pane) state \(index) drew no setting", sourceLocation: sourceLocation)
        }
        #expect(reported == Set(SettingsItem.allCases.filter { $0.pane == pane }), sourceLocation: sourceLocation)
    }
}
