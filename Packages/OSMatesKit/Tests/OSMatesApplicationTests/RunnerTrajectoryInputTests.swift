import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0203: the worker notes each input of the video's session, with the request's seq.
extension VirtualMachineRunnerTests {
    @Test(.timeLimit(.minutes(1))) func notesEachInputOfTheSessionOnItsVideo() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        _ = try await runner.beginControl(ControlState(Self.lease))
        try await runner.startVideo(
            into: Self.videoFile, session: session, limits: VideoLimits(maxBytes: 1 << 30, keepsInputs: true))
        let video = try #require(machine.videos.first)
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 20), button: .left, count: 1, modifiers: [])
        try await AuditContext.$seq.withValue(41) {
            try await runner.perform([click, .type("hi")], by: .agent(session), origin: .agent, frame: nil)
        }
        try await runner.perform([.press(Keystroke(.b))], by: .window, origin: .person)
        #expect(video.notes.map(\.input.action) == [.click, .type])
        #expect(video.notes.map(\.seq) == [41, 41])
        #expect(video.notes.last?.input.text == "hi", "the text as sent, not the keystrokes it maps to")
        #expect((video.notes.first?.input.x, video.notes.first?.input.y) == (10, 20))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func notesNothingOnAVideoThatKeepsNoInputs() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        _ = try await runner.beginControl(ControlState(Self.lease))
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        try await runner.perform([.press(Keystroke(.a))], by: .agent(session), origin: .agent, frame: nil)
        #expect(video.notes.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }
}
