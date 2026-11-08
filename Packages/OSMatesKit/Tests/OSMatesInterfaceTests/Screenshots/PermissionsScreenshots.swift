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

// Synthetic agents, grants and questions keep personal data out of screenshots.
@MainActor
enum PermissionsFixtures {
    static let now = Date(timeIntervalSince1970: 1_794_045_600)
    static let claude = AgentClient(
        key: "identifier \"com.anthropic.claude-code\" and certificate leaf[subject.OU] = Q6L2SF6YDW", kind: .team,
        name: "claude-code", organization: "Anthropic PBC",
        signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)", executable: "/Users/alex/.local/bin/claude",
        reportedName: "claude-code")
    static let codex = AgentClient(
        key: "identifier \"codex\" and certificate leaf[subject.OU] = 2DC432GLL2", kind: .team, name: "codex",
        organization: "OpenAI OpCo, LLC", signer: "Developer ID Application: OpenAI OpCo, LLC (2DC432GLL2)",
        executable: "/opt/homebrew/bin/codex", reportedName: "codex-mcp-client")
    static let debian = VirtualMachineID()
    static let ubuntu = VirtualMachineID()
    static let ubuntuClone = VirtualMachineID()
    static let fedora = VirtualMachineID()
    static let windows = VirtualMachineID()
    static let alpine = VirtualMachineID()
    static let session = AgentSessionID.process(MachineOwner(processIdentifier: 4242, startedAt: now))
    static let names: [VirtualMachineID: String] = [
        debian: "debian", ubuntu: "ubuntu", ubuntuClone: "ubuntu-2", fedora: "fedora", windows: "windows-11",
        alpine: "alpine",
    ]
    static let library: [(id: VirtualMachineID, name: String)] = [
        (debian, "debian"), (ubuntu, "ubuntu"), (fedora, "fedora"), (windows, "windows-11"), (alpine, "alpine"),
    ]

    static func grant(
        _ client: AgentClient, _ target: PermissionTarget, _ scopes: Set<AgentScope>, hours: Double? = nil,
        folders: [FolderAllowance] = [], needsConfirmation: Bool = false
    ) -> PermissionGrant {
        PermissionGrant(
            clientKey: client.key, target: target, scopes: scopes, folders: folders,
            grantedAt: now.addingTimeInterval(-3600), expiresAt: hours.map { now.addingTimeInterval($0 * 3600) },
            needsConfirmation: needsConfirmation)
    }

    static func question(
        _ sequence: UInt64, _ client: AgentClient, _ subject: ApprovalSubject,
        transport: AgentSession.Transport = .mcp
    ) -> ApprovalRequest {
        ApprovalRequest(
            sequence: sequence, client: client, session: session, transport: transport, subject: subject,
            createdAt: now)
    }

    static let useWindows = question(
        1, codex,
        .grant(
            GrantQuestion(
                target: .machine(windows), machineName: "windows-11", needed: [.observe, .input],
                offered: Set(AgentScope.allCases),
                shares: [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/alex/Projects"))],
                administrator: "alex")))
    static let copyFromDebian = question(
        2, claude,
        .copy(
            CopyQuestion(
                direction: .toMac, machine: debian, machineName: "debian", guestPath: "/home/alex/build/report.pdf",
                hostPath: "/Users/alex/Downloads/report.pdf", folder: "/Users/alex/Downloads")))

    // This Mac's two questions, and a paired Mac's.
    static let waiting = [
        WaitingQuestion(useWindows), WaitingQuestion(copyFromDebian),
        WaitingQuestion(
            question(3, claude, .useAgain(machine: VirtualMachineID(), name: "macos-26")), mac: RemoteDeviceID(),
            macName: "Mac mini"),
    ]

    static var permissions: AgentPermissions {
        AgentPermissions(
            clients: [
                KnownClient(client: claude, firstSeen: now.addingTimeInterval(-86400 * 12), lastSeen: now),
                KnownClient(
                    client: codex, firstSeen: now.addingTimeInterval(-86400 * 3),
                    lastSeen: now.addingTimeInterval(-600),
                    profile: .operator),
            ],
            grants: [
                grant(claude, .machine(debian), [.observe, .input, .execUser]),
                grant(
                    claude, .machine(debian), [.hostTransfer], hours: 5,
                    folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)]),
                grant(claude, .machine(ubuntu), [.observe, .input], hours: 20),
                grant(claude, .newMachines, [.lifecycle]),
                grant(codex, .machine(fedora), [.observe, .guestFiles], hours: 8),
                grant(codex, .machine(debian), [], needsConfirmation: true),
                grant(codex, .machine(debian), [.observe]),
            ],
            questions: [useWindows, copyFromDebian], machineNames: names,
            creatorAccess: [
                CreatorAccess(machine: ubuntuClone, client: claude.key, scopes: [.observe, .input], origin: ubuntu),
                CreatorAccess(machine: fedora, client: codex.key, scopes: []),
            ])
    }

    static func model(_ permissions: AgentPermissions = permissions) async throws -> PermissionsModel {
        let now = now
        let model = PermissionsModel(access: FakeAgentAccess(permissions), now: { now })
        await model.load()
        try #require(model.isLoaded)
        return model
    }

    // Each kind of question, and a paired Mac's, with the Mac's name.
    static func questions() -> [(String, ApprovalRequest, String?)] {
        let forward = try? PortForward(parsing: "8080:80")
        let unsigned = AgentClient(
            key: "path:/Users/alex/bin/agent-helper", kind: .unsigned, name: "agent-helper",
            executable: "/Users/alex/bin/agent-helper")
        return [
            ("use-machine", useWindows, nil),
            (
                "create-machines",
                question(
                    3, claude,
                    .grant(
                        GrantQuestion(
                            target: .newMachines, machineName: nil, needed: [.lifecycle], offered: [.lifecycle]))),
                nil
            ),
            (
                "copy-to-machine",
                question(
                    4, claude,
                    .copy(
                        CopyQuestion(
                            direction: .toGuest, machine: debian, machineName: "debian",
                            guestPath: "/home/alex/notes.txt", hostPath: "/Users/alex/Documents/notes.txt"))),
                nil
            ),
            ("copy-to-mac", copyFromDebian, nil),
            (
                "read-file",
                question(
                    5, claude, .hostFile(path: "/Users/alex/Downloads/debian-13-arm64.qcow2", purpose: "vm_create")),
                nil
            ),
            ("delete", question(6, codex, .deleteMachine(machine: fedora, name: "fedora", snapshots: 3)), nil),
            ("use-again", question(7, claude, .useAgain(machine: ubuntu, name: "ubuntu"), transport: .command), nil),
            (
                "forward-ports",
                question(
                    8, codex,
                    .forward(
                        ForwardQuestion(
                            machine: debian, machineName: "debian", forwards: forward.map { [$0] } ?? []))),
                nil
            ),
            ("paired-mac", useWindows, "Mac mini"),
            (
                "unsigned",
                question(
                    9, unsigned,
                    .grant(
                        GrantQuestion(
                            target: .machine(ubuntu), machineName: "ubuntu", needed: [.observe],
                            offered: Set(AgentScope.allCases)))),
                nil
            ),
        ]
    }
}
