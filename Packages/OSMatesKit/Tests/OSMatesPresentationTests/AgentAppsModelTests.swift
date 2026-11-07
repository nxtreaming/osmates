import Foundation
import OSMatesDomain
import OSMatesPresentation
import Synchronization
import Testing

// Settings > Agents over a setup that records what the sheet planned and applied (ADR-0107 point 2).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AgentAppsModelTests {
    final class Clients: Sendable {
        struct State {
            var apps: [AgentApp] = []
            var plans: [(id: String, profile: AgentProfile?)] = []
            var applied: [(id: String, profile: AgentProfile?)] = []
            var listings = 0
            var missing: String?
            var changedOnce = false
            var waits = false
            var cancelled = false
        }

        let state = Mutex(State())

        func setup(canRegister: Bool = true) -> AgentAppsSetup {
            AgentAppsSetup(
                apps: { [self] in
                    state.withLock { state in
                        state.listings += 1
                        return state.apps
                    }
                },
                plan: { [self] id, profile in try plan(id, profile) },
                terminalCommand: { id, profile in
                    "'/Applications/OSMates.app/Contents/Helpers/osmates' mcp install \(id)"
                        + (profile == .full ? "" : " --profile \(profile.rawValue)")
                }, canRegister: canRegister)
        }

        func plan(_ id: String, _ profile: AgentProfile?) throws -> AgentAppPlan {
            let missing = state.withLock { state in
                state.plans.append((id, profile))
                return state.missing
            }
            if let missing {
                return AgentAppPlan(missing: missing)
            }
            let args = profile.map { $0 == .full ? #"["mcp"]"# : #"["mcp", "--profile", "\#($0.rawValue)"]"# }
            let lines =
                args.map { [AgentAppPlan.Line(.added, #""args": \#($0)"#)] }
                ?? [AgentAppPlan.Line(.removed, #""args": ["mcp"]"#)]
            let change = AgentAppPlan.Change(
                file: "~/.cursor/mcp.json", lines: [AgentAppPlan.Line(.unchanged, #""command": "osmates","#)] + lines,
                backup: "~/.cursor/mcp.json.osmates-backup")
            return AgentAppPlan(changes: [change]) { [self] in
                let (changed, waits) = state.withLock { state in
                    defer { state.changedOnce = false }
                    return (state.changedOnce, state.waits)
                }
                if changed {
                    throw AgentAppsSetup.ChangedSincePlan()
                }
                if waits {
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        state.withLock { $0.cancelled = true }
                        throw error
                    }
                }
                state.withLock { $0.applied.append((id, profile)) }
            }
        }
    }

    static func app(
        _ id: String, installed: AgentApp.Installed = .yes, state: AgentApp.State = .notConnected,
        locatedBy: [String] = []
    ) -> AgentApp {
        AgentApp(
            id: id, name: id.capitalized, installed: installed, files: [file(".\(id)/mcp.json", state)],
            locatedBy: locatedBy, nextStep: .restart)
    }

    static func file(_ path: String, _ state: AgentApp.State) -> AgentApp.File {
        AgentApp.File(url: URL(filePath: "/Users/alex/\(path)"), path: "~/\(path)", state: state)
    }

    let clients = Clients()

    func model(canRegister: Bool = true) async -> AgentAppsModel {
        let model = AgentAppsModel(setup: clients.setup(canRegister: canRegister))
        await model.refresh()
        return model
    }

    // inv-c: an app whose settings can't be read is neither on this Mac nor not found.
    @Test func groupsAppsByWhetherTheyAreOnThisMac() async {
        clients.state.withLock {
            $0.apps = [
                Self.app("codex", installed: .no), Self.app("cursor"), Self.app("zed", installed: .no),
                Self.app("hermes", installed: .unknown, state: .unreadable("line 3: a value was expected.")),
            ]
        }
        let model = await model()
        #expect(model.apps(.yes).map(\.id) == ["cursor"])
        #expect(model.apps(.no).map(\.id) == ["codex", "zed"])
        #expect(model.apps(.unknown).map(\.id) == ["hermes"])
    }

    @Test func statesOfEachRegistration() async {
        let states: [AgentApp.State] = [
            .notConnected, .connected(.readOnly), .connectedToAnother, .unreadable("line 3: a value was expected."),
        ]
        clients.state.withLock { $0.apps = states.enumerated().map { Self.app("app\($0.offset)", state: $0.element) } }
        let model = await model()
        #expect(model.apps.map(\.state) == states)
        #expect(model.apps.map(\.isConnected) == [false, true, true, false])
        #expect(model.apps[1].profile == .readOnly)
    }

    // OSMates' entry is this app's only when it runs this app's osmates with a profile osmates reads.
    @Test func aFilesEntrySaysWhoItConnects() {
        let osmates = "/Applications/OSMates.app/Contents/Helpers/osmates"
        #expect(AgentApp.state(of: nil, osmates: osmates) == .notConnected)
        #expect(
            AgentApp.state(of: AgentApp.Entry(program: osmates, profile: .operator), osmates: osmates)
                == .connected(.operator))
        #expect(
            AgentApp.state(of: AgentApp.Entry(program: "/opt/homebrew/bin/osmates", profile: .full), osmates: osmates)
                == .connectedToAnother)
        #expect(
            AgentApp.state(of: AgentApp.Entry(program: osmates, profile: nil), osmates: osmates) == .connectedToAnother)
        #expect(AgentApp.state(of: AgentApp.Entry(program: nil, profile: nil), osmates: osmates) == .connectedToAnother)
    }

    // inv-c: Xcode's two files, one connected, are each listed, and Change… starts from the connected one's tools.
    @Test func filesThatDisagreeAreMixed() {
        let xcode = AgentApp(
            id: "xcode", name: "Xcode", installed: .yes,
            files: [
                Self.file("Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude.json", .notConnected),
                Self.file("Library/Developer/Xcode/CodingAssistant/codex/config.toml", .connected(.readOnly)),
            ], nextStep: .restart)
        #expect(xcode.state == .mixed && xcode.isConnected && xcode.profile == .readOnly)
        #expect(xcode.files.map(\.state) == [.notConnected, .connected(.readOnly)])

        let agreeing = AgentApp(
            id: "xcode", name: "Xcode", installed: .yes,
            files: [Self.file("a.json", .connected(.full)), Self.file("b.toml", .connected(.full))], nextStep: .restart)
        #expect(agreeing.state == .connected(.full))
    }

    @Test func connectPlansThenApplies() async throws {
        clients.state.withLock { $0.apps = [Self.app("cursor")] }
        let model = await model()
        await model.connect(model.apps[0])
        let sheet = try #require(model.sheet)
        #expect(sheet.action == .connect && sheet.profile == .full && sheet.canApply)
        #expect(sheet.plan?.changes.first?.lines.last == AgentAppPlan.Line(.added, #""args": ["mcp"]"#))
        #expect(sheet.plan?.changes.first?.backup == "~/.cursor/mcp.json.osmates-backup")
        await model.apply()
        #expect(model.sheet == nil)
        #expect(clients.state.withLock { $0.applied.map(\.profile) } == [.full])
        #expect(model.done?.action == .connect)
        #expect(clients.state.withLock { $0.listings } == 2)
    }

    // inv-c: a second apply of the same app is announced too.
    @Test func eachApplyIsItsOwn() async throws {
        clients.state.withLock { $0.apps = [Self.app("cursor")] }
        let model = await model()
        await model.connect(model.apps[0])
        await model.apply()
        let first = try #require(model.done)
        await model.change(model.apps[0])
        await model.choose(.readOnly)
        await model.apply()
        let second = try #require(model.done)
        #expect(first.id != second.id && first.app.id == second.app.id)
        #expect(first.action == .connect && second.action == .change)
    }

    @Test func changeShowsOnlyTheArguments() async throws {
        clients.state.withLock { $0.apps = [Self.app("cursor", state: .connected(.full))] }
        let model = await model()
        await model.change(model.apps[0])
        #expect(model.sheet?.profile == .full)
        await model.choose(.readOnly)
        let change = try #require(model.sheet?.plan?.changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged } == [
                AgentAppPlan.Line(.added, #""args": ["mcp", "--profile", "read-only"]"#)
            ])
        #expect(clients.state.withLock { $0.plans.map(\.profile) } == [.full, .readOnly])
    }

    @Test func disconnectPlansTheRemoval() async throws {
        clients.state.withLock { $0.apps = [Self.app("cursor", state: .connected(.operator))] }
        let model = await model()
        await model.disconnect(model.apps[0])
        #expect(model.sheet?.action == .disconnect)
        #expect(model.sheet?.plan?.changes.first?.lines.last == AgentAppPlan.Line(.removed, #""args": ["mcp"]"#))
        #expect(clients.state.withLock { $0.plans.map(\.profile) } == [nil])
        await model.apply()
        #expect(clients.state.withLock { $0.applied.map(\.profile) } == [nil])
    }

    @Test func aFileChangedMeanwhilePlansAgain() async throws {
        clients.state.withLock {
            $0.apps = [Self.app("cursor")]
            $0.changedOnce = true
        }
        let model = await model()
        await model.connect(model.apps[0])
        await model.apply()
        let sheet = try #require(model.sheet)
        #expect(sheet.replanned && sheet.phase == .ready && sheet.failure == nil)
        #expect(clients.state.withLock { $0.plans.count } == 2)
        await model.apply()
        #expect(model.sheet == nil && clients.state.withLock { $0.applied.count } == 1)
    }

    @Test func aMissingClaudeGivesTheTerminalCommandWithTheProfile() async throws {
        clients.state.withLock {
            $0.apps = [Self.app("claude-code")]
            $0.missing = "claude"
        }
        let model = await model()
        await model.connect(model.apps[0])
        #expect(model.sheet?.needsTerminal == true && model.sheet?.canApply == false)
        #expect(model.sheet?.terminalCommand.hasSuffix("mcp install claude-code") == true)
        await model.choose(.operator)
        #expect(model.sheet?.terminalCommand.hasSuffix("mcp install claude-code --profile operator") == true)
        await model.apply()
        #expect(clients.state.withLock { $0.applied.isEmpty })
    }

    @Test func aClientAVariableCanMoveOffersTheTerminalCommand() async throws {
        clients.state.withLock { $0.apps = [Self.app("codex", locatedBy: ["CODEX_HOME"])] }
        let model = await model()
        await model.connect(model.apps[0])
        let sheet = try #require(model.sheet)
        #expect(sheet.app.locatedBy == ["CODEX_HOME"] && sheet.canApply)
        #expect(sheet.terminalCommand.hasSuffix("mcp install codex"))
    }

    @Test func cancelEndsTheApply() async throws {
        clients.state.withLock {
            $0.apps = [Self.app("cursor")]
            $0.waits = true
        }
        let model = await model()
        await model.connect(model.apps[0])
        let applying = Task { await model.apply() }
        while model.sheet?.phase != .applying {
            await Task.yield()
        }
        model.cancel()
        await applying.value
        #expect(model.sheet == nil)
        #expect(clients.state.withLock { $0.cancelled && $0.applied.isEmpty })
    }

    // Another tool or a second Connect while one applies would start a second `claude mcp` beside it.
    @Test func theToolsStayWhileAnApplyRuns() async throws {
        clients.state.withLock {
            $0.apps = [Self.app("cursor")]
            $0.waits = true
        }
        let model = await model()
        await model.connect(model.apps[0])
        let applying = Task { await model.apply() }
        while model.sheet?.phase != .applying {
            await Task.yield()
        }
        await model.choose(.readOnly)
        #expect(model.sheet?.profile == .full && model.sheet?.phase == .applying)
        await model.apply()
        #expect(clients.state.withLock { $0.plans.count } == 1)
        model.cancel()
        await applying.value
        #expect(clients.state.withLock { $0.applied.isEmpty })
    }

    @Test func aReadOnlyVolumeTurnsConnectOff() async {
        clients.state.withLock { $0.apps = [Self.app("cursor")] }
        let model = await model(canRegister: false)
        #expect(!model.canRegister && !model.canConnect)
    }

    @Test func refreshesWhenAsked() async {
        let model = await model()
        #expect(model.apps.isEmpty)
        clients.state.withLock { $0.apps = [Self.app("zed")] }
        await model.refresh()
        #expect(model.apps.map(\.id) == ["zed"])
    }
}
