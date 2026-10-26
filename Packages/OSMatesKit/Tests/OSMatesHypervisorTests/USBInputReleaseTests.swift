import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// A takeover's release on the engine: every key and button up at once, in place of the reports the guest has yet to
// read, so that it never waits behind the input it stops (ADR-0085).
extension USBInputTests {
    @Test(.timeLimit(.minutes(1))) func releaseAllReplacesWhatTheGuestHasNotRead() async throws {
        let input = USBInput()
        Self.configure(input, armed: false)
        try await input.perform([.keyDown(.shift)], width: 800, height: 600)
        #expect(input.keyboard.backlog.waiting == 1)

        input.releaseAll()

        #expect(input.keyboard.backlog.waiting == 1)
        guard case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) else {
            Issue.record("no report waits")
            return
        }
        #expect(report == USBInput.keyboardReport(modifiers: 0))
        input.releaseAll()
        #expect(input.keyboard.backlog.waiting == 0, "nothing changes, nothing goes")
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledClickLeavesNoButtonDown() async throws {
        let input = USBInput()
        Self.configure(input, armed: false)
        try await input.perform([.buttonDown(.left, at: DisplayPoint(x: 400, y: 300))], width: 800, height: 600)

        input.releaseAll()

        var last: Data?
        while case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 7) {
            last = report
        }
        #expect(last?.first == 0, "the button is up")
        #expect(
            last.map { Array($0.dropFirst().prefix(4)) }
                == Array(
                    USBInput.tabletReport(DisplayPoint(x: 400, y: 300), width: 800, height: 600, buttons: 0).dropFirst()
                        .prefix(4)))
    }

    // A takeover during typing: the key down the guest had yet to read never reaches it.
    @Test(.timeLimit(.minutes(1))) func typingStopsWhenCancelledAndTheUnreadKeyIsReplaced() async throws {
        let input = USBInput()
        Self.configure(input, armed: false)
        let typing = Task { try await input.perform([.type("ABCDEFGHIJKLMNOP")], width: 800, height: 600) }
        while input.keyboard.backlog.waiting == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }

        typing.cancel()
        _ = await typing.result
        input.releaseAll()

        var reports: [Data] = []
        while case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
            reports.append(report)
        }
        #expect(reports == [USBInput.keyboardReport(modifiers: 0)], "\(reports.map { Array($0) })")
    }
}
