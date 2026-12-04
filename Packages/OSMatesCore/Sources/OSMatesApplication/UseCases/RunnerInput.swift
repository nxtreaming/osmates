import Foundation
import OSMatesDomain

// Callers' input and the window's, which take the input turn one at a time.
extension VirtualMachineRunner {
    func withInputTurn<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        try await inputTurns.run(body)
    }

    // A pause that began while the caller waited for its turn refuses it too (ADR-0046).
    func withInputTurnWhileRunning<Result: Sendable>(_ body: () async throws -> Result) async throws -> Result {
        try refuseWhilePaused()
        return try await withInputTurn {
            try refuseWhilePaused()
            return try await body()
        }
    }

    // Pasting goes through the guest agent; everything else to the machine's keyboard and pointer. An agent's actions
    // go one at a time, each after the window showed its pointer at the target, and the person's touch stops the one in
    // flight and the rest (ADR-0077 point 9, ADR-0085).
    // The guest's layout is asked before the turn, and text and shortcuts are mapped on it in the turn (ADR-0115,
    // ADR-0125).
    public func perform(
        _ actions: [InputAction], by caller: InputCaller, origin: InputOrigin, frame: FrameID?
    ) async throws {
        let layout = await guestLayout(for: actions, by: caller)
        guard origin == .agent else {
            try await withInputTurnWhileRunning {
                let actions = try mapped(actions, on: layout, by: caller)
                try await perform(inTurn: actions, by: caller, frame: frame, layout: layout)
            }
            return
        }
        try refuseAgentInput()
        try await runAgentInput { try await self.performAgent(actions, by: caller, layout: layout, frame: frame) }
    }

    // In the next input turn, so that the input the caller queued before its end has gone (ADR-0074).
    public func callerEnded(_ caller: InputCaller) async {
        await withInputTurn {
            shortcutKeys[caller] = nil
            await letGo(of: heldByCallers.end(caller))
        }
    }

    public func showWindow() async {
        await showWindowForThePerson()
    }

    // Each display's state the points are checked against, none for actions without points. A frame the display left
    // is refused first, so that a smaller display says so rather than that a point is outside it (ADR-0108). A frame
    // is of its first point's display (ADR-0226).
    private func checkPoints(of actions: [InputAction], frame: FrameID?) async throws -> [Int: DisplayState] {
        let displays = Set(actions.flatMap(\.displays))
        guard !displays.isEmpty else { return [:] }
        var shown: [Int: DisplayState] = [:]
        for display in displays.sorted() {
            do {
                try assignment?.spec.checkDisplay(display)
            } catch {
                throw ServiceError.invalidInput(String(describing: error))
            }
            shown[display] = try await withRunningMachine { try await $0.displayState(display: display) }
        }
        if let first = InputAction.frameDisplay(of: actions), let state = shown[first] {
            do {
                try await Self.refusingOutdated { try InputAction.check(actions, against: frame, shown: state) }
            } catch let error as InputError {
                throw ServiceError.invalidInput(error.description)
            }
        }
        do {
            for action in actions {
                try action.validate { shown[$0].map { ($0.width, $0.height) } }
            }
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        return shown
    }

    // Presses and releases are noted as each goes, so a stop or a refused frame leaves no key held (ADR-0108).
    private func performAgent(
        _ actions: [InputAction], by caller: InputCaller, layout: GuestTyping?, frame: FrameID?
    ) async throws {
        let sent = actions
        let actions = try mapped(actions, on: layout, by: caller)
        try refuseUnmappedDisplays(in: actions)
        let shown = try await checkPoints(of: actions, frame: frame)
        var pressed = HeldInput()
        for (index, action) in actions.enumerated() {
            try Task.checkCancellation()
            try refuseAgentInput()
            let isRelease =
                switch action {
                case .keyUp, .buttonUp: true
                default: false
                }
            if !isRelease {
                heldByCallers.note(action, by: caller)
            }
            let cue = action.points.first.flatMap { shown[$0.display] }.flatMap {
                AgentPointerCue(action: action, width: $0.width, height: $0.height, epoch: $0.frame.epoch)
            }
            await approach(cue)
            try Task.checkCancellation()
            await performed(cue)
            let started = ContinuousClock.now
            if case .paste(let text) = action {
                try await pasteText(text)
                try Task.checkCancellation()
                try await pressPasteShortcut(on: layout)
            } else {
                do {
                    try await send([action], frame: frame)
                } catch let error as ServiceError {
                    if case .frameOutdated = error {
                        for release in pressed.releases(at: pointer ?? DisplayPoint(x: 0, y: 0)) {
                            heldByCallers.note(release, by: caller)
                        }
                        await letGo(of: pressed)
                    }
                    throw error
                }
            }
            // Each input of the session's video as the agent sent it, typed text as its text (ADR-0203).
            if case .agent(let session) = caller, let video = videos[session]?.recording,
                let input = TrajectoryInput(action: index < sent.count ? sent[index] : action)
            {
                await video.note(input, seq: AuditContext.seq, from: started, to: .now)
            }
            if isRelease {
                heldByCallers.note(action, by: caller)
            }
            pressed.note(action)
        }
    }

    private func perform(
        inTurn actions: [InputAction], by caller: InputCaller, frame: FrameID?, layout: GuestTyping?
    ) async throws {
        _ = try await checkPoints(of: actions, frame: frame)
        // Before they go: of a list that fails part way, any may have.
        for action in actions {
            heldByCallers.note(action, by: caller)
        }
        var pending: [InputAction] = []
        for action in actions {
            guard case .paste(let text) = action else {
                pending.append(action)
                continue
            }
            if !pending.isEmpty {
                try await send(pending, frame: frame)
                pending = []
            }
            try await pasteText(text)
            try await pressPasteShortcut(on: layout)
        }
        if !pending.isEmpty {
            try await send(pending, frame: frame)
        }
    }

    // In the caller's input turn. The machine compares the frame once more, with the size it scales the points by.
    func send(_ actions: [InputAction], frame: FrameID? = nil) async throws {
        await placePendingPointer()
        try await withRunningMachine { machine in
            do {
                try await Self.refusingOutdated { try await machine.perform(actions, shown: frame) }
            } catch let error as InputError {
                throw ServiceError.invalidInput(error.description)
            }
        }
        if let point = actions.last(where: { !$0.points.isEmpty })?.points.last {
            pointer = point
        }
    }

    // osmatesd names the machine (ADR-0104).
    private static func refusingOutdated<Result>(_ body: () async throws -> Result) async throws -> Result {
        do {
            return try await body()
        } catch InputError.frameOutdated(let frame, let width, let height, let isResizing) {
            throw ServiceError.frameOutdated(
                machine: nil, frame: frame, width: width, height: height, isResizing: isResizing)
        }
    }

    // In the input turn. The window's own keys are the person's, which capture's end lets go.
    func letGoOfCallersInput() async {
        shortcutKeys = [:]
        await letGo(of: heldByCallers.endAll())
    }

    // In the input turn. Each goes on its own, as a key the machine lacks went nowhere.
    private func letGo(of held: HeldInput) async {
        // A button goes down at a point, so the pointer is known once one is down.
        for release in held.releases(at: pointer ?? DisplayPoint(x: 0, y: 0)) {
            try? await send([await fitted(release)])
        }
    }

    // Once the input in its turn, if any, is done, so that what it presses goes up too.
    func letGoOfCallersInputAfterTheTurn() {
        Task { await withInputTurn { await letGoOfCallersInput() } }
    }

    func readWindowInputs(from machine: any RunningMachine) async {
        for await input in machine.windowInputs {
            windowInput(input)
        }
    }

    // As any caller's input, so that the pointer it moves is where a resize puts it back (ADR-0044); each turn takes
    // what came while it waited, which a drop can make seconds of: moves in a row as the last of them, and scrolls in a
    // row as one. A point the display left behind as it changed size is dropped.
    // A paused guest takes none of it, and no error says so; a release still goes, so that nothing stays pressed once
    // the guest runs again, a button's where the pointer was before the pause, so that a drag ends there (ADR-0046).
    // The held pointer's mouse reports in a row with the same buttons merge, and a pinch's steps in a row merge; while
    // paused only a mouse report that lets buttons go and a pinch's end go, without motion, wheel or notches
    // (ADR-0113).
    private func windowInput(_ input: WindowInput) {
        guard let input = pauseReason == nil ? input : whilePaused(input) else { return }
        switch (windowInputs.last, input) {
        case (.action(.move)?, .action(.move)):
            windowInputs[windowInputs.count - 1] = input
        case (
            .action(.scroll(_, let waitingX, let waitingY, let waitingModifiers))?,
            .action(.scroll(let point, let x, let y, let modifiers))
        )
        where waitingModifiers == modifiers:
            windowInputs[windowInputs.count - 1] = .action(
                .scroll(at: point, deltaX: waitingX + x, deltaY: waitingY + y, modifiers: modifiers))
        case (.pointer(.mouse(let waiting))?, .pointer(.mouse(let report))) where waiting.buttons == report.buttons:
            windowInputs[windowInputs.count - 1] = .pointer(
                .mouse(
                    MouseReport(
                        deltaX: waiting.deltaX + report.deltaX, deltaY: waiting.deltaY + report.deltaY,
                        buttons: report.buttons, wheelX: waiting.wheelX + report.wheelX,
                        wheelY: waiting.wheelY + report.wheelY)))
        case (.pointer(.zoom(_, let waiting, false))?, .pointer(.zoom(let point, let notches, let ends))):
            windowInputs[windowInputs.count - 1] = .pointer(.zoom(at: point, notches: waiting + notches, ends: ends))
        default:
            windowInputs.append(input)
        }
        guard !isSendingWindowInput else { return }
        isSendingWindowInput = true
        Task { await sendWindowInputs() }
    }

    private func whilePaused(_ input: WindowInput) -> WindowInput? {
        switch input {
        case .action(.keyUp):
            return input
        case .action(.buttonUp(let button, let point)):
            let seen = windowInputs.last(where: { !$0.points.isEmpty })?.points.last ?? pointer
            return .action(.buttonUp(button, at: seen ?? point))
        case .pointer(.mouse(let report)):
            let before = windowInputs.compactMap(\.mouseButtons).last ?? mouseButtons
            guard !report.moves, !report.turnsTheWheel, report.buttons.isSubset(of: before),
                report.buttons != before
            else { return nil }
            return input
        case .pointer(.zoom(let point, _, true)):
            return .pointer(.zoom(at: point, notches: 0, ends: true))
        default:
            return nil
        }
    }

    private func sendWindowInputs() async {
        while !windowInputs.isEmpty {
            await withInputTurn {
                let inputs = windowInputs
                windowInputs = []
                for input in inputs {
                    switch input {
                    case .action(let action):
                        let action = await fitted(action)
                        heldByCallers.note(action, by: .window)
                        try? await send([action])
                    case .pointer(.mouse(let report)):
                        mouseButtons = report.buttons
                        try? await performWindowPointer(.mouse(report))
                        if report.moves {
                            pointer = nil
                        }
                    case .pointer(let windowPointer):
                        try? await performWindowPointer(windowPointer)
                    }
                }
            }
        }
        isSendingWindowInput = false
    }

    private func performWindowPointer(_ windowPointer: WindowPointer) async throws {
        try await withRunningMachine { machine in try await machine.perform(windowPointer) }
    }

    // The view has let the button go, so the guest's goes up too, at its display's edge if the display shrank while
    // it waited.
    func fitted(_ action: InputAction) async -> InputAction {
        guard case .buttonUp(let button, let point) = action,
            let shown = try? await withRunningMachine({ try await $0.displayState(display: point.display) })
        else { return action }
        return .buttonUp(
            button,
            at: DisplayPoint(
                x: min(point.x, shown.width - 1), y: min(point.y, shown.height - 1), display: point.display))
    }

    // Before any later input, without waiting for a paste that holds the input turn (ADR-0044). An input still running
    // sets `pointer` only when it ends.
    func placePointer(on display: DisplaySpec) async {
        let isQueued = pointerReturnsInto != nil
        pointerReturnsInto = display
        if inputTurns.takeIfFree() {
            defer { inputTurns.pass() }
            await placePendingPointer()
            return
        }
        guard !isQueued else { return }
        Task { await withInputTurn { await placePendingPointer() } }
    }

    // Display 0's size changed; a pointer on another display stays where it is.
    var pointerPlace: DisplayPoint? {
        guard let pointer, pointer.display == 0, let display = pointerReturnsInto else { return nil }
        return DisplayPoint(x: min(pointer.x, display.width - 1), y: min(pointer.y, display.height - 1))
    }

    // In the input turn.
    private func placePendingPointer() async {
        while let display = pointerReturnsInto {
            if let point = pointerPlace,
                (try? await withRunningMachine({ try await $0.perform([.move(to: point)]) })) != nil
            {
                pointer = point
            }
            if pointerReturnsInto == display {
                pointerReturnsInto = nil
            }
        }
    }
}

extension WindowInput {
    fileprivate var points: [DisplayPoint] {
        if case .action(let action) = self { action.points } else { [] }
    }

    fileprivate var mouseButtons: Set<MouseButton>? {
        if case .pointer(.mouse(let report)) = self { report.buttons } else { nil }
    }
}
