import Foundation
import OSMatesDomain
import OSMatesExpectations
import Testing

@testable import OSMatesHypervisor

// A takeover's release on the engine: every key and button up at once, in place of the reports the guest has yet to
// read, so that it never waits behind the input it stops (ADR-0085).
extension USBInputTests {
    @Test(.timeLimit(.minutes(1))) func releaseAllReplacesWhatTheGuestHasNotRead() async throws {
        let input = Self.patient()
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
        while case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 8) {
            last = report
        }
        #expect(last == USBInput.tabletReport(DisplayPoint(x: 400, y: 300), width: 800, height: 600, buttons: 0))
    }

    // A drag that ends over a display the pointer can't reach lets the button go where the pointer is (ADR-0226).
    @Test(.timeLimit(.minutes(1))) func aButtonGoesUpOnADisplayThatTakesNoPointer() async throws {
        let input = USBInput()
        Self.configure(input, armed: false)
        let map = TabletMap(sizes: [0: (800, 600), 1: (800, 600)], layout: nil, takesEveryDisplay: false)
        try await input.perform([.buttonDown(.left, at: DisplayPoint(x: 400, y: 300))], map: map)
        try await input.perform([.buttonUp(.left, at: DisplayPoint(x: 10, y: 10, display: 1))], map: map)
        await #expect(throws: InputError.displayLayoutUnknown(1)) {
            try await input.perform([.move(to: DisplayPoint(x: 10, y: 10, display: 1))], map: map)
        }

        let reports = Self.drain(input.tablet)
        #expect(
            reports.last == USBInput.tabletReport(DisplayPoint(x: 400, y: 300), width: 800, height: 600, buttons: 0))
    }

    // The report keeps its ID first, and the button, wheel and pan bytes after it are 0; X and Y stay (ADR-0113).
    @Test(.timeLimit(.minutes(1))) func releaseAllLetsTheTabletsButtonsGoWithItsReportID() {
        let input = USBInput()
        Self.configure(input, armed: false)
        input.tablet.send(
            USBInput.tabletReport(DisplayPoint(x: 400, y: 300), width: 800, height: 600, buttons: 3, wheel: 2, pan: 1))

        input.releaseAll()

        let reports = Self.drain(input.tablet)
        #expect(reports == [USBInput.tabletReport(DisplayPoint(x: 400, y: 300), width: 800, height: 600, buttons: 0)])
        #expect(reports.first?.first == USBInput.PointerReport.id)
    }

    @Test(.timeLimit(.minutes(1))) func releaseAllLetsTheMousesButtonsGo() {
        let input = USBInput()
        Self.configureAll(input)
        input.mouse.send(USBInput.mouseReport(buttons: 1, deltaX: 30, deltaY: 4))

        input.releaseAll()

        #expect(Self.drain(input.mouse) == [USBInput.mouseReport(buttons: 0)], "no motion goes with it")
    }

    // A restored tablet and mouse with nothing down send nothing; with a button down, one release each.
    @Test(.timeLimit(.minutes(1))) func releaseAfterRestoreReadsTheReportAfterItsID() throws {
        let input = USBInput()
        Self.configureAll(input)
        input.tablet.send(USBInput.tabletReport(DisplayPoint(x: 5, y: 5), width: 10, height: 10, buttons: 0))
        _ = Self.drain(input.tablet)
        let quiet = USBInput()
        try quiet.tablet.restore(input.tablet.capture())
        try quiet.mouse.restore(input.mouse.capture())
        quiet.releaseAfterRestore()
        #expect(quiet.tablet.backlog.waiting == 0 && quiet.mouse.backlog.waiting == 0)

        input.mouse.send(USBInput.mouseReport(buttons: 2, deltaX: 9))
        _ = Self.drain(input.mouse)
        let held = USBInput()
        try held.mouse.restore(input.mouse.capture())
        held.releaseAfterRestore()
        #expect(Self.drain(held.mouse) == [USBInput.mouseReport(buttons: 0)])
    }

    @Test(.timeLimit(.minutes(1))) func releaseAllEndsAPinch() async throws {
        let input = Self.patient()
        Self.configureAll(input)
        try await input.zoom(at: DisplayPoint(x: 5, y: 5), notches: -1, ends: false, width: 800, height: 600)

        input.releaseAll()
        _ = Self.drain(input.keyboard)
        try await input.zoom(at: DisplayPoint(x: 5, y: 5), notches: 0, ends: true, width: 800, height: 600)

        #expect(Self.drain(input.keyboard).isEmpty, "the pinch's end after a release lets nothing up")
    }

    // A takeover during typing: the key down the guest had yet to read never reaches it.
    @Test(.timeLimit(.minutes(1))) func typingStopsWhenCancelledAndTheUnreadKeyIsReplaced() async throws {
        let input = Self.patient()
        Self.configure(input, armed: false)
        let typing = Task { try await input.perform([.type("ABCDEFGHIJKLMNOP")], width: 800, height: 600) }
        try await eventually(every: .milliseconds(5)) { input.keyboard.backlog.waiting > 0 }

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
