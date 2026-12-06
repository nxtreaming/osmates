import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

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
