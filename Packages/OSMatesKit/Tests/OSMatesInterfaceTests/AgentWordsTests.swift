import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import Testing

@testable import OSMatesPresentation

// Permissions' rows, creator rows and the Agent Question window's titles in the app's own words (ADR-0155 point 11).
@Suite struct AgentWordsTests {
    static let claude = AgentClient(
        key: "k", kind: .team, name: "claude-code", organization: "Anthropic PBC",
        signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)")
    static let dev = VirtualMachineID()
    static let clone = VirtualMachineID()
    static let names = [dev: "dev", clone: "dev-2"]
    static let end = Date(timeIntervalSince1970: 2_000_000_000)

    static func row(
        _ lasting: [AgentScope: PermissionsModel.Lasting], asksAgain: Bool = false, limit: AgentProfile? = nil
    ) -> PermissionsModel.TargetRow {
        PermissionsModel.TargetRow(
            client: "k", target: .machine(dev), scopes: Set(lasting.keys), folders: [], until: nil,
            duration: .always, asksAgain: asksAgain, lasting: lasting, limit: limit)
    }

    @Test func aRowSaysWhatItGivesAndUntilWhen() {
        let always = Self.row([.observe: .always, .input: .always, .execUser: .always])
        let listed = ["see the screen", "type and click", "run programs"].formatted(.list(type: .and))
        #expect(AgentWords.scopes(always.scopes, on: always.target) == "S" + listed.dropFirst())
        #expect(AgentWords.lasting(always) == "Always")
        let day = Self.row([.observe: .until(Self.end)])
        #expect(AgentWords.lasting(day) == "Until \(Formats.precise(Self.end))")
        let mixed = Self.row([.observe: .always, .hostTransfer: .until(Self.end)])
        #expect(AgentWords.lasting(mixed) == "Partly until \(Formats.precise(Self.end))")
        #expect(AgentWords.lasting(Self.row([.observe: .always, .input: .session])) == "Partly for its session")
        let twoEnds = Self.row([.observe: .until(Self.end), .input: .until(Self.end.addingTimeInterval(3600))])
        #expect(AgentWords.lasting(twoEnds) == "Partly until \(Formats.precise(Self.end))", "24 Hours given twice")
        #expect(AgentWords.lasting(Self.row([.observe: .always], asksAgain: true)) == "Asks again first")
        #expect(AgentWords.scopes([.lifecycle], on: .newMachines) == "Create, clone and run throwaway machines")
        #expect(AgentWords.scopes([], on: .machine(Self.dev)) == "Nothing allowed")
    }

    // A machine's Settings shows a row in one line, with the Access Limit below Full (ADR-0143).
    @Test func aRowInOneLineCarriesTheLimit() {
        let row = Self.row([.observe: .always], limit: .operator)
        #expect(AgentWords.row(row) == "See the screen. Always. Limited by Operator.")
    }

    @Test func aCreatorRowSaysWhereItsAccessComesFrom() {
        let clone = CreatorAccess(machine: Self.clone, client: "k", scopes: [.observe], origin: Self.dev)
        #expect(
            AgentWords.creator(clone, by: Self.claude, names: Self.names)
                == "Made by “claude-code”. It may do with “dev-2” what it may do with “dev”.")
        #expect(AgentWords.showSource(of: clone, names: Self.names) == "Show Permissions of “dev”")
        let made = CreatorAccess(machine: Self.dev, client: "k", scopes: [.observe, .input])
        let may = ["see the screen", "type and click"].formatted(.list(type: .and))
        #expect(
            AgentWords.creator(made, names: Self.names) == "It may \(may) with “dev” while it may create machines.")
        #expect(AgentWords.showSource(of: made, names: Self.names) == "Show New Machines Permissions")
        let orphan = CreatorAccess(machine: Self.clone, client: "k", scopes: [], origin: VirtualMachineID())
        #expect(
            AgentWords.creator(orphan, names: Self.names)
                == "It may do nothing with “dev-2”, as the machine it was cloned from is gone.")
    }

    // The window's title, which VoiceOver reads and the Window menu lists, names the agent by its signature.
    @Test func theQuestionIsTheWindowsTitle() {
        let grant = ApprovalSubject.grant(
            GrantQuestion(target: .machine(Self.dev), machineName: "dev", needed: [.observe], offered: [.observe]))
        #expect(AgentWords.question(grant, client: Self.claude) == "Allow “claude-code” by Anthropic PBC to use “dev”?")
        let delete = ApprovalSubject.deleteMachine(machine: Self.dev, name: "dev", snapshots: 2)
        #expect(
            AgentWords.question(delete, client: Self.claude) == "Allow “claude-code” by Anthropic PBC to delete “dev”?")
        #expect(AgentWords.moreWaiting(2) == "2 more waiting")
        #expect(AgentWords.revokeEverything(for: Self.claude) == "Revoke Everything for “claude-code”…")
    }

    // The button each question and each target without a grant repeats, as VoiceOver's list of buttons shows it.
    @Test func aRowsButtonNamesItsAgentAndWhatItActsOn() {
        let grant = ApprovalSubject.grant(
            GrantQuestion(target: .machine(Self.dev), machineName: "dev", needed: [.observe], offered: [.observe]))
        #expect(AgentWords.answer(grant, client: Self.claude) == "Answer “claude-code”: Use “dev”…")
        #expect(
            AgentWords.allow(Self.claude, on: .machine(Self.dev), names: Self.names) == "Allow “claude-code” on “dev”…")
        #expect(
            AgentWords.allow(Self.claude, on: .newMachines, names: Self.names) == "Allow “claude-code” on New Machines…"
        )
    }

    @Test func noStringHasADashOrAMiddleDot() {
        let words =
            [
                AgentWords.revokeEverythingMessage, AgentWords.noQuestionsWaiting,
                AgentWords.limit(.adHoc) ?? "", AgentWords.limit(.unidentified) ?? "",
            ] + AgentScope.allCases.map { AgentWords.scope($0, administrator: "alex") }
        #expect(words.allSatisfy { !$0.contains("\u{2014}") && !$0.contains("\u{00B7}") })
    }
}
