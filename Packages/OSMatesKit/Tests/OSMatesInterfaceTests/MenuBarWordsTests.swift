import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// The menu bar extra's lines: the questions, and each machine's status (ADR-0111, ADR-0155).
@MainActor
@Suite struct MenuBarWordsTests {
    static let studio = RemoteDeviceID()

    static func question(_ name: String) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(), sequence: 1, client: AgentClient(key: name, kind: .team, name: name),
            session: .process(MachineOwner(processIdentifier: 5, startedAt: Date(timeIntervalSince1970: 1))),
            subject: .useAgain(machine: VirtualMachineID(), name: "ubuntu"), createdAt: .now, state: .pending)
    }

    func line(_ questions: [WaitingQuestion]) throws -> String {
        let content = MenuBarContent(
            items: [], isLoaded: true, isUnreachable: false, isUpdating: false, questions: questions)
        return MenuBarWords.questions(try #require(content.questions))
    }

    @Test func oneQuestionNamesItsAgentAndMoreSayHowMany() throws {
        let mine = WaitingQuestion(Self.question("claude-code"))
        let theirs = WaitingQuestion(Self.question("codex"), mac: Self.studio, macName: "Mac mini")
        let agent = AgentWords.name(mine.question.client)

        #expect(try line([mine]) == "\(agent) asks for permission…")
        #expect(try line([theirs]) == "\(AgentWords.name(theirs.question.client)) asks for permission on “Mac mini”…")
        #expect(try line([mine, theirs]) == "2 questions are waiting…")
    }

    // The window and the extra say it alike.
    @Test func aViewedMachineNamesItsDevicesOnce() {
        #expect(ViewedWords.viewed(by: []) == nil)
        #expect(ViewedWords.viewed(by: ["Studio"]) == "Viewed from “Studio”")
        #expect(ViewedWords.viewed(by: ["Studio", "iPhone", "Studio"]) == "Viewed from “Studio” and “iPhone”")
        #expect(!ViewedWords.help.isEmpty)
    }

    // A paused machine's line says what holds it; the overlays have lines of their own.
    @Test func aMachinesFirstLineIsItsPhase() {
        let running = MachineStatus(MachineCondition(phase: .running))
        #expect(MenuBarWords.status(of: running, system: .linux) == "Running")
        var held = MachineStatus(MachineCondition(phase: .paused))
        held.phase = .paused(.volumeFull(path: "/m/disk.img"))
        #expect(MenuBarWords.status(of: held, system: .linux) == "Paused: the Mac’s disk is full")
        held.phase = .paused(.person)
        #expect(MenuBarWords.status(of: held, system: .linux) == "Paused")
    }
}
