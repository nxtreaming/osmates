import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// Settings > Agents and Settings > Remote in words: one fact a line, never joined with a middle dot (ADR-0155).
@Suite struct AgentsRemoteWordsTests {
    static func file(_ path: String, _ state: AgentApp.State) -> AgentApp.File {
        AgentApp.File(url: URL(filePath: "/Users/alex/\(path)"), path: "~/\(path)", state: state)
    }

    @Test func aRowSaysItsStateEachFilesWhenTheyDifferOrWhyItCantBeRead() {
        let cursor = AgentApp(
            id: "cursor", name: "Cursor", installed: .yes, files: [Self.file(".cursor/mcp.json", .connected(.full))],
            nextStep: .restart)
        #expect(AgentAppWords.detail(of: cursor) == "Connected with Full tools")

        let xcode = AgentApp(
            id: "xcode", name: "Xcode", installed: .yes,
            files: [
                Self.file("Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude.json", .connected(.full)),
                Self.file("Library/Developer/Xcode/CodingAssistant/codex/config.toml", .notConnected),
            ], nextStep: .restart)
        #expect(
            AgentAppWords.detail(of: xcode) == """
                ~/Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude.json: Connected with Full tools
                ~/Library/Developer/Xcode/CodingAssistant/codex/config.toml: Not Connected
                """)
        #expect(AgentAppWords.state(xcode.state) == "Connected in Some of Its Settings")

        let reason = "~/.zed/settings.json, line 4: a value was expected after the colon."
        let zed = AgentApp(
            id: "zed", name: "Zed", installed: .unknown, files: [Self.file(".zed/settings.json", .unreadable(reason))],
            nextStep: .restart)
        #expect(AgentAppWords.detail(of: zed) == reason)
    }

    // inv-c: an announcement for each apply, with the app's next step.
    @Test func anApplySaysWhatItDidAndWhatIsNext() {
        let app = AgentApp(
            id: "cursor", name: "Cursor", installed: .yes, files: [Self.file(".cursor/mcp.json", .notConnected)],
            nextStep: .restart)
        #expect(
            AgentAppWords.done(AgentAppsModel.Done(app: app, action: .connect))
                == "Connected Cursor. Then restart Cursor.")
    }

    // Each row's one button says which app, token or Mac it acts on, as VoiceOver's list of buttons shows it.
    @Test func aRowsButtonNamesWhatItActsOn() {
        let cursor = AgentApp(
            id: "cursor", name: "Cursor", installed: .yes, files: [Self.file(".cursor/mcp.json", .notConnected)],
            nextStep: .restart)
        #expect(AgentAppWords.connect(cursor) == "Connect “Cursor”…")
        let connected = AgentApp(
            id: "cursor", name: "Cursor", installed: .yes, files: [Self.file(".cursor/mcp.json", .connected(.full))],
            nextStep: .restart)
        #expect(AgentAppWords.connect(connected) == "Change “Cursor”…")
        let token = RemoteToken(
            name: "ci", profile: .readOnly, createdAt: Date(timeIntervalSince1970: 1_793_700_000), lastUsedAt: nil)
        #expect(RemoteWords.revoke(token) == "Revoke “ci”…")
        #expect(RemoteWords.unpair(Self.mini.name) == "Unpair “Mac mini”…")
    }

    @Test func aTokenSaysOneFactALine() {
        let now = Date(timeIntervalSince1970: 1_793_700_000)
        let token = RemoteToken(name: "ci", profile: .readOnly, createdAt: now, lastUsedAt: nil)
        #expect(RemoteWords.token(token, sessions: 0) == "Read Only tools")
        #expect(RemoteWords.token(token, sessions: 1) == "Read Only tools\n1 session now")
        #expect(RemoteWords.token(token, sessions: 2) == "Read Only tools\n2 sessions now")
        let expiring = RemoteToken(
            name: "ci", profile: .operator, createdAt: now, expiresAt: now.addingTimeInterval(86_400 * 30))
        let lines = RemoteWords.token(expiring, sessions: 0).split(separator: "\n")
        #expect(lines.count == 2 && lines[0] == "Operator tools" && lines[1].hasPrefix("Expires "))
        for words in [
            RemoteWords.token(expiring, sessions: 3), RemoteWords.paired(Self.mini), RemoteWords.reached(Self.studio),
        ] {
            #expect(!words.contains("\u{00B7}"), "\(words)")
        }
    }

    static let mini = PairedMac(
        name: "Mac mini", fingerprint: DeviceFingerprint(spki: Data("Mac mini".utf8)),
        pairedAt: Date(timeIntervalSince1970: 1_793_700_000))
    static let studio = RemoteMac(
        name: "Studio", fingerprint: DeviceFingerprint(spki: Data("Studio".utf8)), address: "studio.local",
        pairedAt: Date(timeIntervalSince1970: 1_793_700_000))

    @Test func aPairedMacSaysWhichWayItConnectsAndItsKey() {
        #expect(RemoteWords.paired(Self.mini) == "Connects to this Mac\nKey \(Self.mini.fingerprint.short)")
        #expect(
            RemoteWords.reached(Self.studio)
                == "This Mac connects to it at studio.local\nKey \(Self.studio.fingerprint.short)")
    }
}
