import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite struct USBInputTests {
    let input = USBInputTests.patient()

    init() {
        for device in [input.keyboard, input.tablet] {
            _ = device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data())
        }
    }

    // The guest polls from its own thread, as vCPUs do, the keyboard before the tablet each time it looks, until it
    // has the five reports or the test ends. The test gives it 10 seconds once the input went in.
    @Test(.timeLimit(.minutes(1))) func aShiftClickReachesTheGuestInOrder() async throws {
        let input = input
        let taken = Mutex<[String]>([])
        let took = FakeSignal()
        let ended = Mutex(false)
        defer { ended.withLock { $0 = true } }
        Thread {
            while taken.withLock({ $0.count }) < 5, !ended.withLock({ $0 }) {
                if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report[0] == 0 ? "shift up" : "shift down") }
                    took.changed()
                }
                if case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report[1] == 0 ? "pointer" : "button down") }
                    took.changed()
                }
                usleep(1000)
            }
        }.start()

        try await input.perform(
            [.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [.shift])], width: 800,
            height: 600)
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let version = took.version
            let left = deadline - .now
            guard taken.withLock({ $0.count }) < 5, left > .zero else { break }
            await took.wait(after: version, upTo: left)
            try Task.checkCancellation()
        }

        #expect(taken.withLock { $0 } == ["shift down", "pointer", "button down", "pointer", "shift up"])
    }

    // A keyboard budget on a clock that stands still, which a loaded host's pauses never run out.
    static func patient<C: Clock<Duration>>(
        keyInterval: Duration = InputAction.keyInterval, wakeTimeout: Duration = .seconds(1),
        idleTimeout: Duration = USBInput.idleTimeout, clock: C = ContinuousClock()
    ) -> USBInput {
        USBInput(
            keyInterval: keyInterval, wakeTimeout: wakeTimeout, idleTimeout: idleTimeout, clock: clock,
            budgetClock: ManualClock())
    }

    static func configure(_ input: USBInput, armed: Bool) {
        for device in [input.keyboard, input.tablet] {
            _ = device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data())
            if armed {
                _ = device.control(USBSetup(requestType: 0x00, request: 0x03, value: 1), data: Data())
            }
        }
    }

    // The guest polls the keyboard, then the tablet, every millisecond. It resumes the keyboard's port 300 ms after
    // input starts waking it, longer than `idleTimeout`, and takes its reports 20 ms after that (ADR-0059).
    static func takenAcrossAWake(_ actions: [InputAction], count: Int) async throws -> [String] {
        let input = patient()
        configure(input, armed: true)
        input.keyboard.setSuspended(true)
        let taken = Mutex<[String]>([])
        let deadline = ContinuousClock.now + .seconds(30)
        Thread {
            var wakingSince: ContinuousClock.Instant?
            var resumedAt: ContinuousClock.Instant?
            while taken.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
                if wakingSince == nil, input.keyboard.isWaking {
                    wakingSince = .now
                }
                if resumedAt == nil, let since = wakingSince, ContinuousClock.now - since >= .milliseconds(300) {
                    input.keyboard.setSuspended(false)
                    resumedAt = .now
                }
                if let resumed = resumedAt, ContinuousClock.now - resumed >= .milliseconds(20),
                    case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8)
                {
                    let name = report == USBInput.keyboardReport(modifiers: 0) ? "keys up" : "keys down"
                    taken.withLock { $0.append(name) }
                }
                if case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report[1] == 0 ? "pointer" : "button down") }
                }
                usleep(1000)
            }
        }.start()

        for action in actions {
            try await input.perform([action], width: 800, height: 600)
        }
        while taken.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        return taken.withLock { $0 }
    }

    @Test(.timeLimit(.minutes(1))) func aShiftClickKeepsItsOrderWhileTheKeyboardWakes() async throws {
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [.shift])

        let taken = try await Self.takenAcrossAWake([click], count: 5)

        #expect(taken == ["keys down", "pointer", "button down", "pointer", "keys up"])
    }

    // `keyboard-wake`'s shape: keys, then a move in the next action.
    @Test(.timeLimit(.minutes(1))) func keysThenAMoveKeepTheirOrderWhileTheKeyboardWakes() async throws {
        let taken = try await Self.takenAcrossAWake([.type("ab"), .move(to: DisplayPoint(x: 10, y: 10))], count: 5)

        #expect(taken == ["keys down", "keys up", "keys down", "keys up", "pointer"])
    }

    // A device the guest never resumes holds the other device's input for the wake timeout, not longer.
    @Test(.timeLimit(.minutes(1))) func stopsWaitingForADeviceThatDoesNotWake() async throws {
        let clock = ManualClock()
        let input = USBInput(wakeTimeout: .milliseconds(200), clock: clock)
        Self.configure(input, armed: true)
        input.keyboard.setSuspended(true)
        input.keyboard.send(USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
        #expect(input.keyboard.isWaking)
        let move = Task { try await input.perform([.move(to: DisplayPoint(x: 10, y: 10))], width: 800, height: 600) }
        defer { move.cancel() }

        try await Self.looksAgain(at: clock)
        clock.advance(by: .milliseconds(199))
        try await Self.looksAgain(at: clock)
        #expect(input.tablet.backlog.waiting == 0, "the move waits for the keyboard")
        clock.advance(by: .milliseconds(1))
        try await eventually(every: .milliseconds(1)) { input.tablet.backlog.waiting == 1 }

        #expect(
            input.tablet.transferIn(endpoint: 1, length: 8)
                == .completed(USBInput.tabletReport(DisplayPoint(x: 10, y: 10), width: 800, height: 600, buttons: 0)))
        try await Self.value(of: move)
    }

    // More reports than the keyboard's queue holds, for a guest that takes them slower than input makes them: none is
    // lost, and the action ends once the guest has them all. While the guest reads, one report at most waits
    // (ADR-0066).
    @Test(.timeLimit(.minutes(1))) func typesMoreThanTheQueueHoldsWithoutLosingAReport() async throws {
        let text = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 24)
        let expected = try Self.reports(typing: text)
        #expect(expected.count > USBHIDDevice.queueLimit)
        let input = Self.patient(keyInterval: .zero)
        Self.configure(input, armed: false)
        let guest = Guest(input)
        defer { guest.finish() }

        try await input.perform([.type(text)], width: 800, height: 600)

        #expect(input.keyboard.backlog.waiting == 0)
        #expect(try await guest.reports(expected.count) == expected)
        #expect(guest.mostWaiting.withLock { $0 } <= 1)
    }

    // A guest that takes none of the keyboard's reports holds input once, not at every action.
    @Test(.timeLimit(.minutes(1))) func waitsOnceForAGuestThatTakesNothing() async throws {
        let clock = ManualClock()
        let input = Self.patient(keyInterval: .zero, clock: clock)
        Self.configure(input, armed: false)
        let first = Task { try await input.perform([.press(Keystroke(.a))], width: 800, height: 600) }
        defer { first.cancel() }

        // A's key up waits for the guest to take its key down, for the idle timeout on the clock.
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting == 1 }
        try await Self.looksAgain(at: clock)
        clock.advance(by: USBInput.idleTimeout - .milliseconds(1))
        try await Self.looksAgain(at: clock)
        #expect(input.keyboard.backlog.waiting == 1, "the key up waits")
        clock.advance(by: .milliseconds(1))
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting == 2 }
        try await Self.value(of: first)

        // The clock stands still from here, so a second wait would never end.
        let second = Task { try await input.perform([.press(Keystroke(.b))], width: 800, height: 600) }
        defer { second.cancel() }
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting == 4 }
        try await Self.value(of: second)
    }

    // MARK: - The keyboard's pace (ADR-0066)

    // A guest that takes the keyboard's reports as the device queues them, as an interrupt transfer it keeps pending
    // completes, once it has waited `late` for each. It records each report with the instant the device stamped its
    // take, when it first saw each, and the most that waited at once. Its reads run on a task that waits for the
    // device's signal; `aShiftClickReachesTheGuestInOrder` keeps a guest on a thread of its own, as a vCPU.
    final class Guest: Sendable {
        let taken = Mutex<[(report: Data, at: ContinuousClock.Instant)]>([])
        let seen = Mutex<[ContinuousClock.Instant]>([])
        let mostWaiting = Mutex(0)
        private let queued = FakeSignal()
        private let took = FakeSignal()
        private let reading = Mutex<Task<Void, Never>?>(nil)

        init(_ input: USBInput, late: @escaping @Sendable (Int) -> Duration = { _ in .zero }) {
            input.keyboard.connect { [queued] in queued.changed() }
            reading.withLock { $0 = Task { [self] in await read(input.keyboard, late: late) } }
        }

        private func read(_ keyboard: USBHIDDevice, late: @Sendable (Int) -> Duration) async {
            while !Task.isCancelled {
                let version = queued.version
                let waiting = keyboard.backlog.waiting
                mostWaiting.withLock { $0 = max($0, waiting) }
                guard waiting > 0 else {
                    await queued.wait(after: version)
                    continue
                }
                seen.withLock { $0.append(.now) }
                let delay = late(taken.withLock { $0.count })
                if delay > .zero {
                    do { try await Task.sleep(for: delay) } catch { return }
                }
                if case .completed(let report) = keyboard.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append((report, keyboard.lastTaken ?? .now)) }
                    took.changed()
                }
            }
        }

        func finish() {
            reading.withLock { $0 }?.cancel()
        }

        // The reports taken once there are `count`, or those taken within 30 seconds.
        func reports(_ count: Int) async throws -> [Data] {
            let deadline = ContinuousClock.now + .seconds(30)
            while true {
                let version = took.version
                let reports = taken.withLock { $0.map(\.report) }
                let left = deadline - .now
                guard left > .zero, reports.count < count else { return reports }
                await took.wait(after: version, upTo: left)
                try Task.checkCancellation()
            }
        }

        var takes: [ContinuousClock.Instant] {
            taken.withLock { $0.map(\.at) }
        }
    }

    // The keyboard's reports for text with Shift held across a run, as on a US layout.
    static func reports(typing text: String) throws -> [Data] {
        var reports: [Data] = []
        for run in try USKeyboardLayout.runs(typing: text) {
            let shift: UInt8 = run.modifiers.contains(.shift) ? 0x02 : 0
            if shift != 0 {
                reports.append(USBInput.keyboardReport(modifiers: shift))
            }
            for key in run.keys {
                reports.append(USBInput.keyboardReport(modifiers: shift, keys: [KeyboardUsage.of(key)]))
                reports.append(USBInput.keyboardReport(modifiers: shift))
            }
            if shift != 0 {
                reports.append(USBInput.keyboardReport(modifiers: 0))
            }
        }
        return reports
    }

    // Each report's slot is a key interval after the one before, so a change two after another comes at least a key
    // interval after it, however late the one between.
    static func keepThePace(_ instants: [ContinuousClock.Instant], _ interval: Duration) -> Bool {
        zip(instants, instants.dropFirst(2)).allSatisfy { $1 - $0 >= interval }
    }

    static func spans(_ instants: [ContinuousClock.Instant]) -> [Duration] {
        zip(instants, instants.dropFirst(2)).map { $1 - $0 }
    }

    @Test(.timeLimit(.minutes(1))) func keyboardReportsReachTheGuestAKeyIntervalApart() async throws {
        let input = Self.patient(keyInterval: .milliseconds(5))
        Self.configure(input, armed: false)
        let guest = Guest(input)
        defer { guest.finish() }
        let expected = try Self.reports(typing: "aBC!d")

        try await input.perform([.type("aBC!d")], width: 800, height: 600)

        let reports = try await guest.reports(expected.count)
        #expect(reports == expected)
        #expect(try XHCITests.typed(reports, of: "aBC!d") == "aBC!d")
        #expect(Self.keepThePace(guest.takes, .milliseconds(5)), "\(Self.spans(guest.takes))")
        #expect(guest.mostWaiting.withLock { $0 } <= 1)
    }

    // A take 30 ms late: the next report goes once it is taken, and the slots start again from there, without a burst
    // to catch up.
    @Test(.timeLimit(.minutes(1))) func aLateTakeMovesTheSlotsOn() async throws {
        let input = Self.patient(keyInterval: .milliseconds(5))
        Self.configure(input, armed: false)
        let guest = Guest(input, late: { $0 == 1 ? .milliseconds(30) : .zero })
        defer { guest.finish() }

        try await input.perform([.type("abc")], width: 800, height: 600)

        _ = try await guest.reports(6)
        let (takes, seen) = (guest.takes, guest.seen.withLock { $0 })
        try #require(takes.count == 6 && seen.count == 6)
        #expect(takes[1] - seen[1] >= .milliseconds(30))
        #expect(seen[2] >= takes[1], "the next report waits for the take")
        #expect(Self.keepThePace(takes, .milliseconds(5)), "\(Self.spans(takes))")
    }

    // A guest that takes each report 4 ms late, under the 10 ms interval: the delays do not add up.
    @Test(.timeLimit(.minutes(1))) func theGuestsDelaysDoNotAddUp() async throws {
        let clock = ManualClock()
        let input = Self.patient(keyInterval: .milliseconds(10), clock: clock)
        Self.configure(input, armed: false)
        let text = "abcdefghijklmno"
        let expected = try Self.reports(typing: text)
        let typing = Task { try await input.perform([.type(text)], width: 800, height: 600) }
        defer { typing.cancel() }

        var taken: [Data] = []
        for index in expected.indices {
            if index > 0 {
                // Counted from the take, the slot would be 14 ms after the last.
                try await eventually(every: .milliseconds(1)) { clock.sleepers == 1 }
                clock.advance(by: .milliseconds(5))
                try #require(clock.sleepers == 1, "report \(index) went before its slot")
                clock.advance(by: .milliseconds(1))
                try #require(clock.sleepers == 0, "report \(index) waits past its slot")
            }
            try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting == 1 }
            clock.advance(by: .milliseconds(4))
            if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                taken.append(report)
            }
        }

        try await Self.value(of: typing)
        #expect(taken == expected)
    }

    // A guest that takes none of the keyboard's reports, as one without a driver for it: once input stops waiting for
    // it, its reports still queue at the pace.
    @Test(.timeLimit(.minutes(1))) func aGuestThatTakesNothingGetsItsReportsAtThePace() async throws {
        let input = Self.patient(keyInterval: .milliseconds(5))
        Self.configure(input, armed: false)
        let queued = Mutex<[ContinuousClock.Instant]>([])
        input.keyboard.connect { queued.withLock { $0.append(.now) } }

        try await input.perform([.type("abcd")], width: 800, height: 600)

        let instants = queued.withLock { $0 }
        try #require(instants.count == 8)
        #expect(instants[1] - instants[0] >= USBInput.idleTimeout)
        #expect(Self.keepThePace(instants, .milliseconds(5)), "\(Self.spans(instants))")
    }

    // A guest held 300 ms in the middle of a text, as for a snapshot: the keys after wait for it and reach it in order,
    // with no more than one report waiting.
    @Test(.timeLimit(.minutes(1))) func aGuestHeldMidTextGetsItsKeysInOrder() async throws {
        let input = Self.patient(keyInterval: .milliseconds(5))
        Self.configure(input, armed: false)
        let guest = Guest(input, late: { $0 == 6 ? .milliseconds(300) : .zero })
        defer { guest.finish() }
        let text = "abcdefghij"
        let expected = try Self.reports(typing: text)

        try await input.perform([.type(text)], width: 800, height: 600)

        #expect(try await guest.reports(expected.count) == expected)
        #expect(guest.mostWaiting.withLock { $0 } <= 1)
        #expect(Self.keepThePace(guest.takes, .milliseconds(5)), "\(Self.spans(guest.takes))")
    }

    // A guest that stops taking the keyboard it read: typing ends at the request's budget, with the key up that was
    // due, rather than queueing the rest of the text.
    @Test(.timeLimit(.minutes(1))) func aGuestThatStopsMidTextEndsTypingAtItsBudget() async throws {
        let budgetClock = ManualClock()
        let input = USBInput(keyInterval: .milliseconds(1), budgetClock: budgetClock)
        Self.configure(input, armed: false)
        let guest = Guest(input, late: { $0 >= 4 ? .seconds(60) : .zero })
        defer { guest.finish() }
        let actions = [InputAction.type("abcdefgh")]
        let budget = InputAction.keyboardBudget(of: actions)
        let typing = Task { try await input.perform(actions, width: 800, height: 600) }
        defer { typing.cancel() }

        // C's key down waits for a take that never comes.
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog == (waiting: 1, taken: 4) }
        try await Self.looksAgain(at: budgetClock)
        budgetClock.advance(by: budget - .milliseconds(1))
        try await Self.looksAgain(at: budgetClock)
        #expect(input.keyboard.backlog == (waiting: 1, taken: 4), "nothing more within the budget")
        budgetClock.advance(by: .milliseconds(2))

        await #expect(throws: InputError.keysTakenTooSlowly(pressed: 3, of: 8)) { try await Self.value(of: typing) }
        #expect(input.keyboard.backlog == (waiting: 2, taken: 4))
    }

    // A task's value, which the test's time limit ends by cancelling the task, as awaiting it alone would not.
    static func value<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // A wait looked at the clock twice more, so it has seen where the clock last moved to.
    static func looksAgain(at clock: ManualClock) async throws {
        let before = clock.looks
        try await eventually(every: .milliseconds(1)) { clock.looks >= before + 2 }
    }

    // A guest that takes each report 50 ms late: typing stops at the request's budget with what went, in the middle of
    // a Shift run, and leaves no key and no modifier down.
    @Test(.timeLimit(.minutes(1))) func aSlowGuestStopsTypingAtItsBudget() async throws {
        let clock = ManualClock()
        let input = USBInput(keyInterval: .zero, clock: clock, budgetClock: clock)
        Self.configure(input, armed: false)
        let text = String(repeating: "ABCDE", count: 40)
        let budget = InputAction.keyboardBudget(of: [.type(text)])
        let ended = Locked(false)
        let typing = Task {
            defer { ended.withLock { $0 = true } }
            try await input.perform([.type(text)], width: 800, height: 600)
        }
        defer { typing.cancel() }

        // The guest takes a report once the keyboard has waited 50 ms of the clock for it.
        var reports: [Data] = []
        while !ended.value {
            try await eventually(every: .milliseconds(1)) { ended.value || input.keyboard.backlog.waiting > 0 }
            let looks = clock.looks
            try await eventually(every: .milliseconds(1)) { ended.value || clock.looks >= looks + 2 }
            guard !ended.value else { break }
            clock.advance(by: .milliseconds(50))
            if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                reports.append(report)
            }
        }
        while case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
            reports.append(report)
        }

        let result = await typing.result
        guard case .failure(let failure) = result,
            case .keysTakenTooSlowly(let pressed, let presses) = failure as? InputError
        else {
            Issue.record("typing ended with \(result)")
            return
        }
        // Key n goes down after 2n - 1 takes: the last key pressed fits in the budget, the next would not.
        let downAt = { (key: Int) in Duration.milliseconds(50) * (2 * key - 1) }
        #expect(presses == 200 && pressed < 200, "\(pressed) of \(presses)")
        #expect(downAt(pressed) <= budget && downAt(pressed + 1) > budget, "\(pressed) pressed, budget \(budget)")
        let expected = try Self.reports(typing: text)
        let lastPress = try #require(reports.lastIndex { $0.dropFirst(2).contains { $0 != 0 } })
        #expect(Array(reports.prefix(lastPress + 2)) == Array(expected.prefix(lastPress + 2)))
        #expect(reports.count == lastPress + 3, "\(reports.suffix(3))")
        #expect(reports[reports.count - 2] == USBInput.keyboardReport(modifiers: 0x02), "a key up with Shift held")
        #expect(reports.last == USBInput.keyboardReport(modifiers: 0), "\(reports.suffix(3))")
    }

    // A key interval of an hour: within the test's minute only the cancel ends the typing.
    @Test(.timeLimit(.minutes(1))) func typingStopsAtTheNextKeyChangeWhenCancelled() async throws {
        let input = USBInput(keyInterval: .seconds(3600))
        Self.configure(input, armed: false)
        let guest = Guest(input)
        defer { guest.finish() }
        let text = "ABCDEFGHIJKLMNOP"
        let typing = Task { try await input.perform([.type(text)], width: 800, height: 600) }
        _ = try await guest.reports(1)

        typing.cancel()
        let result = await typing.result

        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("typing ended with \(result)")
            return
        }
        let queued = input.keyboard.backlog
        try await Task.sleep(for: .milliseconds(30))
        let later = input.keyboard.backlog
        #expect(later.taken + later.waiting == queued.taken + queued.waiting, "a report went after the throw")
        let reports = try await guest.reports(later.taken + later.waiting)
        let expected = try Self.reports(typing: text)
        #expect(!reports.isEmpty && reports == Array(expected.prefix(reports.count)))
    }

    // A guest that takes nothing: the wait for its take ends at the cancel, not at the idle timeout, here an hour past
    // the test's minute.
    @Test(.timeLimit(.minutes(1))) func aCancelledWaitEndsAtOnce() async throws {
        let input = USBInput(idleTimeout: .seconds(3600))
        Self.configure(input, armed: false)
        let typing = Task { try await input.perform([.press(Keystroke(.a))], width: 800, height: 600) }
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting > 0 }

        typing.cancel()
        let result = await typing.result

        guard case .failure(let error) = result else {
            Issue.record("typing ended without an error")
            return
        }
        #expect(error is CancellationError, "\(error)")
    }

    // The window's keys come one request each, as the runner sends them: they keep the pace too.
    @Test(.timeLimit(.minutes(1))) func thePersonsKeysKeepThePace() async throws {
        let input = Self.patient()
        Self.configure(input, armed: false)
        let guest = Guest(input)
        defer { guest.finish() }

        for action in [InputAction.keyDown(.a), .keyUp(.a), .keyDown(.b), .keyUp(.b)] {
            try await input.perform([action], width: 800, height: 600)
        }

        _ = try await guest.reports(4)
        let takes = guest.takes
        try #require(takes.count == 4)
        #expect(Self.keepThePace(takes, InputAction.keyInterval), "\(Self.spans(takes))")
    }

    // The keyboard's reports for an action that uses no other device, which a guest takes as they come.
    func keyboardReports(of action: InputAction) async throws -> [Data] {
        let guest = Guest(input)
        defer { guest.finish() }
        let before = input.keyboard.backlog.taken
        try await input.perform([action], width: 800, height: 600)
        return try await guest.reports(input.keyboard.backlog.taken - before)
    }

    func tabletReports() -> [Data] {
        var taken: [Data] = []
        while case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 8) {
            taken.append(report)
        }
        return taken
    }

    // Windows moves its pointer when the mode changes, so the engine no longer knows where it is (ADR-0044).
    @Test(.timeLimit(.minutes(1))) func forgetsThePointerWhenTheModeChanges() async throws {
        try await input.perform([.move(to: DisplayPoint(x: 1500, y: 900))], width: 1600, height: 1000)
        _ = tabletReports()

        input.forgetPointer()

        #expect(input.pointer == nil && tabletReports().isEmpty, "no report goes to the guest")
        try await input.perform([.move(to: DisplayPoint(x: 1279, y: 799))], width: 1280, height: 800)
        let expected = USBInput.tabletReport(DisplayPoint(x: 1279, y: 799), width: 1280, height: 800, buttons: 0)
        #expect(tabletReports() == [expected] && input.pointer == DisplayPoint(x: 1279, y: 799))
    }

    @Test(.timeLimit(.minutes(1))) func aModifierAlreadyHeldStaysHeldAfterAKeystroke() async throws {
        _ = try await keyboardReports(of: .keyDown(.shift))

        let keystroke = try await keyboardReports(of: .press(Keystroke(.a, modifiers: [.shift])))

        // Shift is bit 1 of the first byte, and A is usage 4.
        #expect(keystroke == [Data([0x02, 0, 0x04, 0, 0, 0, 0, 0]), Data([0x02, 0, 0, 0, 0, 0, 0, 0])])
    }

    // The key array's Logical and Usage Maximum, read item by item (HID 1.11 section 6.2.2): Logical values are
    // signed, so 255 needs a two-byte item; usages are unsigned.
    static func keyArrayMaximums() -> (logical: Int, usage: Int)? {
        let descriptor = USBHIDDevice.Profile.keyboard.reportDescriptor
        var index = 0
        var logical = 0
        var usage = 0
        var count = 0
        var size = 0
        while index < descriptor.count {
            let prefix = descriptor[index]
            let length = [0, 1, 2, 4][Int(prefix & 0x03)]
            let bytes = Array(descriptor[index + 1..<index + 1 + length])
            let unsigned = bytes.reversed().reduce(0) { $0 << 8 | Int($1) }
            let signed = bytes.last.map { $0 & 0x80 != 0 ? unsigned - (1 << (8 * length)) : unsigned } ?? 0
            switch prefix & 0xFC {
            case 0x24: logical = signed
            case 0x28: usage = unsigned
            case 0x94: count = unsigned
            case 0x74: size = unsigned
            case 0x80 where count == 6 && size == 8: return (logical, usage)
            default: break
            }
            index += 1 + length
        }
        return nil
    }

    @Test func aRequestsLineCarriesTheTabletsBacklogItsWakeAndTheLastHold() {
        let line = USBInput.tabletLine(
            before: (waiting: 0, taken: 1534), after: (waiting: 0, taken: 1537), waking: true,
            waited: .microseconds(290_400), sinceHold: .milliseconds(27))
        #expect(
            line == "tablet 0 waiting 1534 taken, then 0 waiting 1537 taken; waking; waited 290.4 ms; "
                + "27.0 ms after a hold")
        let unheld = USBInput.tabletLine(
            before: (waiting: 2, taken: 0), after: (waiting: 2, taken: 0), waking: false, waited: .zero,
            sinceHold: nil)
        #expect(unheld.hasSuffix("not waking; waited 0.0 ms; no hold yet"))
    }

    // HID 1.11 section 5.10: a usage past the declared maximum changes nothing, so the ISO and JIS usages need it past
    // 0x91 (ADR-0054).
    @Test func descriptorDeclaresUsagesUpTo0xFF() throws {
        let maximums = try #require(Self.keyArrayMaximums())
        #expect(maximums.logical == 0xFF && maximums.usage == 0xFF)
    }

    @Test func everyKeysUsageIsInTheDeclaredRange() throws {
        let maximums = try #require(Self.keyArrayMaximums())
        for key in Key.allCases where key.modifier == nil {
            let usage = Int(KeyboardUsage.of(key))
            #expect(usage <= maximums.logical && usage <= maximums.usage, "\(key)")
        }
    }

    // The boot report the firmware reads stays: modifiers, a reserved byte and six keys.
    @Test func bootReportLayoutIsUnchanged() {
        let profile = USBHIDDevice.Profile.keyboard
        #expect(profile.subclass == 1 && profile.bootProtocol == 1 && profile.reportLength == 8)
        #expect(USBInput.keyboardReport(modifiers: 0x08, keys: [0x64]) == Data([0x08, 0, 0x64, 0, 0, 0, 0, 0]))
    }

    @Test(.timeLimit(.minutes(1))) func reportsTheISOAndJISUsages() async throws {
        let usages: [(Key, UInt8)] = [
            (.intlBackslash, 0x64), (.keypadComma, 0x85), (.intlRo, 0x87), (.kanaMode, 0x88), (.intlYen, 0x89),
            (.convert, 0x8A), (.nonConvert, 0x8B), (.lang1, 0x90), (.lang2, 0x91),
        ]
        for (key, usage) in usages {
            let reports = try await keyboardReports(of: .press(Keystroke(key)))
            #expect(reports == [Data([0, 0, usage, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 0])], "\(key)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func f13ReachesTheKeyboardReport() async throws {
        let reports = try await keyboardReports(of: .press(Keystroke(.f13)))

        #expect(reports == [Data([0, 0, 0x68, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 0])])
    }
}
