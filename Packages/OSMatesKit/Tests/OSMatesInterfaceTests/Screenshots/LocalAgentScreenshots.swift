import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The Agent window: the form before the start, no agent found, a conversation with a plan, a tool call and its diff,
// and the agent's question (ADR-0200).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LocalAgentScreenshots {
    let screenshots = Screenshots()
    let suite = "com.osmates.tests.local-agent-shots.\(UUID().uuidString)"
    static let size = CGSize(width: 560, height: 720)
    static let claude = LocalAgentProgram(name: "Claude Code", executable: "/opt/homebrew/bin/claude-agent-acp")
    static let session = LocalAgentSessionID("sess-1")

    func model(_ agents: FakeLocalAgents, machine: LocalAgentModel.Machine? = nil) -> LocalAgentModel {
        LocalAgentModel(
            machine: machine,
            dependencies: LocalAgentModel.Dependencies(
                agents: agents, finder: agents,
                server: {
                    LocalAgentServer(name: "osmates", command: "/usr/bin/true", arguments: ["mcp", $0.rawValue])
                },
                preference: LocalAgentPreference(suite: suite)),
            home: "/Users/ana/Projects/site")
    }

    @Test func beforeTheStart() async throws {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let found = model(FakeLocalAgents(found: [Self.claude]))
        await found.findPrograms()
        try expectDrawn(
            await screenshots.shoot(LocalAgentView(model: found), surface: "agent", state: "setup", size: Self.size))
        let none = model(FakeLocalAgents())
        await none.findPrograms()
        try expectDrawn(
            await screenshots.shoot(LocalAgentView(model: none), surface: "agent", state: "none-found", size: Self.size)
        )
    }

    @Test func aConversation() async throws {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let agents = FakeLocalAgents(found: [Self.claude])
        let model = model(agents, machine: LocalAgentModel.Machine(id: VirtualMachineID(), name: "ubuntu"))
        await model.findPrograms()
        await model.start()
        let connection = try #require(agents.connection)
        model.draft = "Serve the site with nginx on ubuntu"
        let turn = Task { await model.send() }
        for _ in 0..<500 where !connection.isInTurn {
            try await Task.sleep(for: .milliseconds(5))
        }
        let edit = LocalAgentToolCall(
            id: "c2", title: "Edit nginx.conf", kind: .edit, status: .completed,
            content: [
                .diff(
                    LocalAgentDiff(
                        path: "/Users/ana/Projects/site/nginx.conf", oldText: "server {\n  listen 80;\n}\n",
                        newText: "server {\n  listen 8080;\n  root /srv/site;\n}\n"))
            ], locations: [.init(path: "/Users/ana/Projects/site/nginx.conf", line: 2)])
        for update in [
            LocalAgentUpdate.plan([
                LocalAgentPlanEntry(content: "Install nginx on ubuntu", priority: .high, status: .completed),
                LocalAgentPlanEntry(content: "Point it at the site", status: .inProgress),
                LocalAgentPlanEntry(content: "Check the page", priority: .low),
            ]),
            .agentText("I'll install **nginx** on `ubuntu`, then point it at the site.", message: "m1"),
            .toolCall(
                LocalAgentToolCall(
                    id: "c1", title: "vm_exec ubuntu: apt-get install -y nginx", kind: .execute, status: .completed)),
            .toolCall(edit),
        ] {
            connection.emit(.update(Self.session, update))
        }
        for _ in 0..<500 where model.entries.count < 5 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try expectDrawn(
            await screenshots.shoot(
                LocalAgentView(model: model), surface: "agent", state: "conversation", size: Self.size))
        connection.endTurn(.endTurn)
        await turn.value
    }

    @Test func theAgentsQuestion() async throws {
        let permission = LocalAgentPermission(
            id: 1, session: Self.session,
            toolCall: .init(
                id: "c3", title: "rm -rf /Users/ana/Projects/site/build", kind: .delete,
                locations: [.init(path: "/Users/ana/Projects/site/build")]),
            options: [
                .init(id: "allow", name: "Allow", kind: .allowOnce),
                .init(id: "always", name: "Always allow rm in this folder", kind: .allowAlways),
                .init(id: "reject", name: "Reject", kind: .rejectOnce),
            ])
        try expectDrawn(
            await screenshots.shoot(
                LocalAgentPermissionView(permission: permission, agent: "Claude Code", answer: { _ in }),
                surface: "agent-question", state: "delete", size: CGSize(width: 480, height: 520)))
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
