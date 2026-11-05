import AppKit
import OSMatesPlatform
import Testing

// A key the machine window routed to the guest stops there: AppKit gets nil for it, not the key again (ADR-0048).
@MainActor @Suite struct LocalEventMonitorTests {
    final class Owner {
        var seen: [NSEvent] = []
        var takes = true
    }

    func key() throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
    }

    func monitor(_ owner: Owner) -> LocalEventMonitor {
        LocalEventMonitor(matching: [.keyDown], owner: owner) { owner, event in
            owner.seen.append(event)
            return owner.takes ? nil : event
        }
    }

    @Test func anEventItsOwnerTookGoesNoFurther() throws {
        let owner = Owner()
        let monitor = monitor(owner)
        defer { monitor.remove() }
        let event = try key()

        #expect(monitor.answer(event) == nil)
        #expect(owner.seen == [event])
    }

    @Test func anEventItsOwnerHandsBackGoesOn() throws {
        let owner = Owner()
        owner.takes = false
        let monitor = monitor(owner)
        defer { monitor.remove() }
        let event = try key()

        #expect(monitor.answer(event) === event)
    }

    @Test func anEventAfterItsOwnerWentGoesOn() throws {
        var owner: Owner? = Owner()
        let monitor = try #require(owner.map(monitor))
        defer { monitor.remove() }
        owner = nil
        let event = try key()

        #expect(monitor.answer(event) === event)
    }
}
