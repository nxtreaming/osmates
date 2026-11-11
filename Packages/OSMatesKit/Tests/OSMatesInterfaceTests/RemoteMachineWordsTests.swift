import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesInterface

// A paired Mac's machine window words what happens on the Mac that runs the machine (ADR-0174).
@MainActor
@Suite struct RemoteMachineWordsTests {
    func model(state: VirtualMachineState = .running) -> RemoteMachineModel {
        RemoteMachineModel(
            machine: RemoteMachine(id: VirtualMachineID(), name: "win11", state: state, system: .windows),
            on: "Studio",
            connection: RemoteMachineModel.Connection(
                open: { FakeViewChannel() }, decoder: FakeFrameDecoder(admitting: true), signIn: { _ in .verified },
                control: { _ in }, sessionUndo: { nil }, undoAgentSession: { _, _ in }, power: { _ in }))
    }

    // ADR-0077 point 10, the machine window's question with the Mac that keeps the copies.
    @Test func theUndoQuestionNamesTheMacThatKeepsTheMachine() {
        let undo = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 1_800_000_000), agent: "Codex",
            savedFirst: .wholeMachine)
        let words = RemoteMachineWords.undoAgentSession(undo, of: model())
        #expect(words.title == "Undo Codex’s session on “win11”?")
        #expect(words.message.contains("Copies on “Studio” stay as they are."))
        #expect(!words.message.contains("this Mac"))
        #expect(words.message.contains("It’s turned off without shutting down"))
        #expect(words.message.hasSuffix("OSMates saves the machine as it is first."))
        #expect(words.action == "Undo Session")

        let stopped = RemoteMachineWords.undoAgentSession(undo, of: model(state: .stopped))
        #expect(!stopped.message.contains("turned off"))
        let here = ConfirmationWords.undoAgentSession(
            agent: "Codex", machine: "win11", returnsTo: undo.createdAt, isRunning: false, savedFirst: nil)
        #expect(here.message.contains("Copies on this Mac stay as they are."))
    }

    @Test func eachCommandSaysWhatTheOtherMacDidNotDo() {
        #expect(
            RemoteMachineWords.failureTitle(.refused(.power(.shutDown), "x"), machine: "win11")
                == "“win11” did not shut down")
        #expect(
            RemoteMachineWords.failureTitle(.refused(.power(.suspend), "x"), machine: "win11")
                == "“win11” was not suspended")
        #expect(
            RemoteMachineWords.failureTitle(.noSessionSnapshot, machine: "win11")
                == "The agent’s session was not undone")
        #expect(
            RemoteMachineWords.failureMessage(.noSessionSnapshot, machine: "win11")
                == "“win11” has no snapshot of an agent’s session to return to.")
        #expect(
            RemoteMachineWords.failureMessage(.refused(.endAgentSession, "No agent."), machine: "win11") == "No agent.")
        #expect(RemoteMachineWords.help(of: .suspend, mac: "Studio").contains("on “Studio”"))
        #expect(RemoteMachineWords.help(of: .shutDown, mac: "Studio") == MachineAction.shutDown.help)
    }

    // The machine window and this one show the same entries (ADR-0048).
    @Test(arguments: [GuestOperatingSystem.windows, .linux, .macOS])
    func everySendKeysEntryHasItsOwnTitle(system: GuestOperatingSystem) {
        for keyboard in [SendKeys.Keyboard.everyKey, .framework] {
            let groups = SendKeys.groups(for: system, keyboard: keyboard).joined()
            let entries = groups + SendKeys.lacking(for: system, keyboard: keyboard)
            let titles = entries.map(SendKeysWords.title)
            #expect(Set(titles).count == titles.count && titles.allSatisfy { !$0.isEmpty }, "\(system) \(keyboard)")
        }
        #expect(SendKeysWords.help(.controlAltDelete, system: .linux) != nil)
        #expect(SendKeysWords.help(.controlAltDelete, system: .windows) == nil)
    }
}
