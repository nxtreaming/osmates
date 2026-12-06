import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface
@testable import OSMatesPresentation

@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct PermissionsScreenshots {
    let screenshots = Screenshots()
    // The library's detail at its default size, and at its narrowest beside the sidebar (ADR-0155 point 2).
    static let size = CGSize(width: 820, height: 640)
    static let narrow = CGSize(width: 460, height: 470)
    static let inspector = CGSize(width: 300, height: 640)
    static let narrowInspector = CGSize(width: 240, height: 470)

    func expect(_ view: some View, _ surface: String, _ state: String, size: CGSize, small: CGSize) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        try await shots.expect(view, state, size: size)
        try await shots.expect(view, state, small: true, size: small)
    }

    func permissions(
        _ model: PermissionsModel, questions: [WaitingQuestion] = PermissionsFixtures.waiting, search: String = "",
        inspector: Bool
    ) -> some View {
        PermissionsView(
            model: model, questions: questions, search: .constant(search),
            machines: model.machineFilter(library: PermissionsFixtures.library),
            isInspectorShown: .constant(inspector), host: PermissionsHost())
    }

    // The inspector at the detail's default size, and the list alone at its narrowest.
    func expect(
        _ model: PermissionsModel, _ state: String, questions: [WaitingQuestion] = PermissionsFixtures.waiting,
        search: String = ""
    ) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "permissions")
        try await shots.expect(
            permissions(model, questions: questions, search: search, inspector: true), state, size: Self.size)
        try await shots.expect(
            permissions(model, questions: questions, search: search, inspector: false), state, small: true,
            size: Self.narrow)
    }

    @Test func permissions() async throws {
        let model = try await PermissionsFixtures.model()
        try await expect(model, "questions-and-creators")

        model.machine = PermissionsFixtures.debian
        try await expect(model, "machine-filter")
        model.machine = PermissionsFixtures.alpine
        try await expect(model, "no-agent-on-machine")
        model.machine = nil

        try await expect(model, "no-results", search: "zzz")

        let empty = try await PermissionsFixtures.model(AgentPermissions())
        try await expect(empty, "empty", questions: [])

        let access = FakeAgentAccess(PermissionsFixtures.permissions)
        let now = PermissionsFixtures.now
        let stale = PermissionsModel(access: access, now: { now })
        await stale.load()
        access.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        await stale.load()
        try #require(stale.isLoaded && stale.problem != nil)
        try await expect(stale, "out-of-date")

        let emptyAccess = FakeAgentAccess()
        let emptyStale = PermissionsModel(access: emptyAccess, now: { now })
        await emptyStale.load()
        emptyAccess.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        await emptyStale.load()
        try #require(emptyStale.isLoaded && emptyStale.problem != nil)
        try await expect(emptyStale, "empty-out-of-date", questions: [])

        let failing = FakeAgentAccess()
        failing.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        let unavailable = PermissionsModel(access: failing)
        await unavailable.load()
        try await expect(unavailable, "unavailable", questions: [])

        try await expect(PermissionsModel(access: FakeAgentAccess()), "loading", questions: [])
    }

    @Test func inspector() async throws {
        let model = try await PermissionsFixtures.model()
        let codex = try #require(model.known(PermissionsFixtures.codex.key))
        try await expect(
            PermissionsInspector(client: codex.client, known: codex), "permissions-inspector", "access-limit",
            size: Self.inspector, small: Self.narrowInspector)
        // Its agent's key is this Mac's claude-code too, whose dates are this Mac's.
        let paired = try #require(PermissionsFixtures.waiting.first { $0.mac != nil })
        let selection = PermissionsModel.Selection.question(paired.id)
        try #require(model.known(paired.question.client.key) != nil)
        try await expect(
            PermissionsInspector(
                client: model.agent(of: selection, among: PermissionsFixtures.waiting),
                known: model.known(of: selection, among: PermissionsFixtures.waiting)),
            "permissions-inspector", "paired-mac", size: Self.inspector, small: Self.narrowInspector)
    }

    @Test func grantEditor() async throws {
        let model = try await PermissionsFixtures.model()
        // Snapshots allowed for 24 Hours after observe and input were, so it ends later.
        var twoEnds = PermissionsFixtures.permissions
        twoEnds.grants.append(
            PermissionsFixtures.grant(
                PermissionsFixtures.claude, .machine(PermissionsFixtures.ubuntu), [.snapshots], hours: 22))
        let twoEndsModel = try await PermissionsFixtures.model(twoEnds)
        let editors: [(String, PermissionsModel, GrantEditor)] = [
            ("allow", model, model.editor()),
            (
                "edit", model,
                model.editor(for: PermissionsFixtures.claude, target: .machine(PermissionsFixtures.debian))
            ),
            (
                "edit-one-duration", model,
                model.editor(for: PermissionsFixtures.codex, target: .machine(PermissionsFixtures.fedora))
            ),
            (
                "edit-two-ends", twoEndsModel,
                twoEndsModel.editor(for: PermissionsFixtures.claude, target: .machine(PermissionsFixtures.ubuntu))
            ),
            ("new-machines", model, model.editor(for: PermissionsFixtures.claude, target: .newMachines)),
            (
                "changed-elsewhere", model,
                {
                    var editor = model.editor(
                        for: PermissionsFixtures.codex, target: .machine(PermissionsFixtures.fedora))
                    editor.set(.snapshots, true)
                    editor.problem = .changedElsewhere
                    return editor
                }()
            ),
        ]
        for (state, model, editor) in editors {
            let view = GrantEditorView(
                model: model, editor: editor, fixedTarget: false, chooseFolder: { nil }, done: {})
            try await expect(
                view, "grant-editor", state, size: GrantEditorView.idealSize, small: GrantEditorView.minimumSize)
        }
    }

    @Test func agentQuestion() async throws {
        for (state, question, mac) in PermissionsFixtures.questions() {
            let waiting = WaitingQuestion(question, mac: mac.map { _ in RemoteDeviceID() }, macName: mac)
            let view = AgentQuestionView(waiting, others: 1) { _ in }
            try await expect(
                view, "agent-question", state, size: AgentQuestionView.idealSize,
                small: AgentQuestionView.minimumSize)
        }
    }
}
