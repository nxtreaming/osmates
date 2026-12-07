import Foundation
import OSMatesDomain

// Windows stops and restarts on the engine (ADR-0060); other guests keep ADR-0049.
extension VirtualMachineRunner {
    var isWindowsOnEngine: Bool {
        guard let spec = assignment?.spec else { return false }
        return spec.boot.engine == .hypervisor && spec.guestSystem == .windows
    }

    // With its display off, Windows takes a press only as a request to turn the display on (ADR-0049).
    func pressPowerButton(_ machine: any RunningMachine) async throws {
        if isWindowsOnEngine {
            await wakeDisplay(machine)
        }
        try await machine.requestStop()
    }

    // Input that holds the turn already turns the display on.
    func wakeDisplay(_ machine: any RunningMachine) async {
        guard !inputTurns.isHeld, let shown = try? await machine.displayState(), shown.width > 1, shown.height > 0,
            !inputTurns.isHeld
        else { return }
        let point = pointer ?? shown.pointer ?? DisplayPoint(x: shown.width / 2, y: shown.height / 2)
        let back = DisplayPoint(x: min(point.x, shown.width - 1), y: min(point.y, shown.height - 1))
        let nudge = DisplayPoint(x: back.x > 0 ? back.x - 1 : back.x + 1, y: back.y)
        await withInputTurn {
            try? await send([.move(to: nudge), .move(to: back)])
        }
        try? await sleep(for: timing.displayWake)
    }

    // MARK: - The stop

    // The runner's clock, so the Mac's sleep counts toward neither the grace, the stall nor the cap.
    struct WindowsStop {
        let started: SuspendingClock.Instant
        // Nil once the stop waits for Windows.
        var graceEnds: SuspendingClock.Instant?
        var asked = false
        var accepted = false
        var pressed = false
        var restarted = false
        var lastPowerOff: SuspendingClock.Instant?
        // A failed read tells nothing.
        var update: WindowsScreen.UpdateWork?
        var readEnded: SuspendingClock.Instant?
        var clearReads = 0
        // Neither the stall nor the cap counts the host's holds, and the grace's end moves out by a hold for the Mac's
        // sleep (ADR-0109).
        var held = Duration.zero
        var heldSince: SuspendingClock.Instant?
        var sleepSince: SuspendingClock.Instant?
        var lastProgress = Duration.zero
        var writes: UInt64?
        var nextWatch: SuspendingClock.Instant?
        var nextDetail: SuspendingClock.Instant?
        var reported: (wait: ShutdownWait, pause: PauseReason?)?

        var isAtWork: Bool { accepted || update != nil || restarted }
        var isWaiting: Bool { graceEnds == nil }

        func unheld(at now: SuspendingClock.Instant) -> Duration {
            now - started - held - (heldSince.map { now - $0 } ?? .zero)
        }

        mutating func noteHold(_ reason: PauseReason?, at now: SuspendingClock.Instant) {
            if reason != nil, heldSince == nil {
                heldSince = now
            } else if reason == nil, let since = heldSince {
                held += now - since
                heldSince = nil
            }
            if reason == .hostAsleep, sleepSince == nil {
                sleepSince = now
            } else if reason != .hostAsleep, let since = sleepSince {
                graceEnds = graceEnds.map { $0 + (now - since) }
                sleepSince = nil
            }
        }
    }

    static let pressingAgain = "Pressing the power button again; Windows has finished its update work."

    // Nil once the machine has stopped or a forced stop took over; else why it is turned off.
    func stopWindows(
        _ machine: any RunningMachine, _ grace: Grace, started: SuspendingClock.Instant, since: Date,
        shown: WindowsScreen.UpdateWork?
    ) async -> String? {
        var stop = WindowsStop(started: started, graceEnds: grace.ends, update: shown)
        while !hasLetGo, !isForcingStop {
            let now = guestNow
            stop.noteHold(pauseReason, at: now)
            if restartedInStop {
                restartedInStop = false
                stop.restarted = true
                stop.clearReads = 0
                stop.lastProgress = stop.unheld(at: now)
            }
            if let landed = landedStopRead {
                landedStopRead = nil
                stop.readEnded = now
                if let lines = landed, await land(lines, in: &stop, machine, grace, at: now) {
                    continue
                }
            }
            if pauseReason != nil {
                if stop.isAtWork {
                    if !stop.isWaiting {
                        await startWaiting(&stop, machine, since: since)
                    } else {
                        await reportWait(&stop, since: since, at: now)
                    }
                } else if pauseReason == .hostAsleep {
                    // The guest is asked once the Mac is awake.
                } else if stop.readEnded == nil {
                    // A Windows the host held before the stop can show its update work.
                    startStopRead()
                } else if !stopReadInFlight {
                    if !grace.isHeldPastTheGrace {
                        await report(.stopping, detail: "Turning the paused machine off.")
                    }
                    return cutReason(asked: stop.asked, grace)
                }
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            if !stop.asked, await machine.canRequestStop {
                stop.asked = true
                if readyAgent() != nil {
                    stop.lastPowerOff = now
                }
                switch await askToShutDown(machine) {
                case .accepted: stop.accepted = true
                case .pressed: stop.pressed = true
                // Asked again once the Mac is awake.
                case .interrupted where pauseReason == .hostAsleep:
                    stop.asked = false
                    stop.lastPowerOff = nil
                case .interrupted: break
                }
                continue
            }
            if stop.asked, await askAgain(&stop, at: now) {
                continue
            }
            if let ends = stop.graceEnds {
                if stop.pressed, !stopReadInFlight, stop.readEnded.map({ now - $0 >= timing.stopReadPause }) ?? true {
                    startStopRead()
                }
                if now >= ends {
                    if stop.isAtWork {
                        await startWaiting(&stop, machine, since: since)
                    } else if !(stop.pressed && stopReadInFlight) {
                        // The cut waits for the read under way, which has its own deadline.
                        return cutReason(asked: stop.asked, grace)
                    }
                }
            } else {
                let unheld = stop.unheld(at: now)
                if let next = stop.nextWatch, now >= next {
                    stop.nextWatch = now + timing.shutdownWatch
                    if let writes = await machine.diskWrites, writes != stop.writes {
                        stop.writes = writes
                        stop.lastProgress = unheld
                    }
                    startStopRead()
                }
                if unheld - stop.lastProgress >= timing.windowsShutdownStall {
                    return Self.stallCut(timing.windowsShutdownStall)
                }
                if unheld >= timing.windowsShutdownCap {
                    return Self.capCut(timing.windowsShutdownCap)
                }
                await reportWait(&stop, since: since, at: now)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // A press-path wait lasts until two reads in a row, a watch apart, find the update screen gone; then the power
    // button is pressed again. True then.
    private func land(
        _ lines: [ScreenText], in stop: inout WindowsStop, _ machine: any RunningMachine, _ grace: Grace,
        at now: SuspendingClock.Instant
    ) async -> Bool {
        let found = WindowsScreen.updateWork(in: lines)
        if stop.isWaiting, let percent = found?.percent, percent != stop.update?.percent {
            stop.lastProgress = stop.unheld(at: now)
        }
        guard stop.isWaiting, !stop.accepted, found == nil else {
            stop.clearReads = 0
            stop.update = found
            return false
        }
        stop.clearReads += 1
        guard stop.clearReads >= 2 else { return false }
        stop.update = nil
        stop.restarted = false
        stop.clearReads = 0
        stop.reported = nil
        stop.nextDetail = nil
        shutdownWait = nil
        log(Self.pressingAgain)
        await report(.stopping, detail: Self.pressingAgain)
        try? await pressPowerButton(machine)
        stop.graceEnds = guestNow + grace.timeout
        return true
    }

    // An agent that answers gets power/off once it is ready, and again at most every `lateAgentEvery`: Windows
    // answers that it already shuts down, and one that aborted the shutdown starts it again. True when it was asked.
    private func askAgain(_ stop: inout WindowsStop, at now: SuspendingClock.Instant) async -> Bool {
        // A restart closes the agent's connection, and Windows may boot back to its desktop.
        if !stop.accepted || stop.restarted {
            startConnectStep()
        }
        guard let agent = readyAgent(), stop.lastPowerOff.map({ now - $0 >= timing.lateAgentEvery }) ?? true else {
            return false
        }
        stop.lastPowerOff = now
        if !stop.isWaiting, !stop.accepted {
            await report(.stopping, detail: Self.askingTheAgent)
        }
        if case .accepted = await askToPowerOff(agent) {
            stop.accepted = true
        }
        return true
    }

    private func startWaiting(_ stop: inout WindowsStop, _ machine: any RunningMachine, since: Date) async {
        let now = guestNow
        stop.graceEnds = nil
        stop.lastProgress = stop.unheld(at: now)
        stop.writes = await machine.diskWrites
        stop.nextWatch = now + timing.shutdownWatch
        startStopRead()
        await reportWait(&stop, since: since, at: now)
    }

    // When the work, the percent or a hold changes, and every `waitDetailEvery`.
    private func reportWait(_ stop: inout WindowsStop, since: Date, at now: SuspendingClock.Instant) async {
        let wait = ShutdownWait(
            work: stop.update == nil ? .shuttingDown : .installingUpdates, percent: stop.update?.percent, since: since)
        let isDue = stop.nextDetail.map { now >= $0 } ?? true
        guard isDue || stop.reported?.wait != wait || stop.reported?.pause != pauseReason else { return }
        stop.reported = (wait, pauseReason)
        stop.nextDetail = now + timing.waitDetailEvery
        shutdownWait = wait
        let minutes = Int(Date.now.timeIntervalSince(since) / 60)
        var detail = Self.waitDetail(wait, minutes: minutes, stall: timing.windowsShutdownStall)
        if let pauseReason {
            detail += " The machine is paused: \(pauseReason.cause); the wait goes on once it runs."
        }
        waitDetail = detail
        log(detail)
        await report(.stopping, detail: detail)
    }

    static func waitDetail(_ wait: ShutdownWait, minutes: Int, stall: Duration) -> String {
        let soFar = minutes < 1 ? "less than a minute so far" : "\(minutes) min so far"
        let risk = "forcing the stop now can leave Windows unable to start."
        switch wait.work {
        case .installingUpdates:
            let progress = wait.percent.map { "\($0)%, \(soFar)" } ?? soFar
            return "Windows is installing updates (\(progress)). It turns the machine off when it has finished; \(risk)"
        case .shuttingDown:
            return "Windows is still shutting down (\(soFar)). It is turned off if it shows no progress for "
                + "\(stall.spoken); \(risk)"
        }
    }

    static func stallCut(_ stall: Duration) -> String {
        "Windows showed no progress for \(stall.spoken) while it shut down, so the machine was turned off as by a "
            + "power cut."
    }

    static func capCut(_ cap: Duration) -> String {
        "Windows was still shutting down after \(cap.spoken), so the machine was turned off as by a power cut."
    }

    // MARK: - Reading the screen

    // One read at a time: of `frame`, or of the screen now. Nil when it could not be read in time.
    func readScreen(_ frame: Data? = nil) -> Task<[ScreenText]?, Never> {
        let previous = screenReads
        let machine = machine
        let reader = screenReader
        let (wait, clock) = (timing.screenReadWait, timing.clock)
        let read = Task<[ScreenText]?, Never> {
            await previous?.value
            guard let reader else { return nil }
            let image: Data
            if let frame {
                image = frame
            } else if let shot = try? await machine?.screenshot(maxPixelSize: nil) {
                image = shot.png
            } else {
                return nil
            }
            return try? await withDeadline(wait, on: clock) { try await reader.recognizeText(in: image) }
        }
        screenReads = Task { _ = await read.value }
        return read
    }

    func startStopRead() {
        guard !stopReadInFlight else { return }
        stopReadInFlight = true
        let read = readScreen()
        Task { [weak self] in
            let lines = await read.value
            await self?.landStopRead(lines)
        }
    }

    private func landStopRead(_ lines: [ScreenText]?) {
        stopReadInFlight = false
        landedStopRead = .some(lines)
    }

    // The window's Shut Down: its notice lasts `shutDownRequestShown`, and for Windows on the engine as long as the
    // screen shows Windows' update work, which the notice then names.
    func followShutDownRequest() async {
        let ends = guestNow + timing.shutDownRequestShown
        if isWindowsOnEngine, screenReader != nil {
            while !Task.isCancelled {
                let left = ends - guestNow
                try? await sleep(for: left > .zero ? min(timing.shutdownWatch, left) : timing.shutdownWatch)
                guard !Task.isCancelled else { return }
                let found = await readScreen().value.flatMap { WindowsScreen.updateWork(in: $0) }
                guard !Task.isCancelled else { return }
                await showUpdateWork(found)
                if found == nil, guestNow >= ends { break }
            }
        } else {
            try? await sleep(until: ends)
        }
        guard !Task.isCancelled else { return }
        await endShutDownRequest()
    }

    private func showUpdateWork(_ found: WindowsScreen.UpdateWork?) async {
        guard state == .running, !isShuttingDown, shutDownRequest != nil else { return }
        let since = shutdownWait?.since ?? .now
        let wait = found.map { ShutdownWait(work: .installingUpdates, percent: $0.percent, since: since) }
        guard wait != shutdownWait else { return }
        shutdownWait = wait
        await report(.running, detail: Self.shutDownRequested)
    }

    // MARK: - Restarts

    // Every restart is an event; a Windows machine's last frame is read off the event loop, one at a time, and the
    // restart counted once the read lands or `restartReadWait` after it, unread.
    func noteRestart(_ lastScreen: Data?) async {
        let boot = restarts.endBoot(at: .now)
        guard isWindowsOnEngine else {
            await record(.restarted(inARow: nil))
            return
        }
        if isShuttingDown {
            restartedInStop = true
        }
        let read: Task<[ScreenText]?, Never>? = lastScreen.map { readScreen($0) }
        let previous = restartCount
        let (wait, clock) = (timing.restartReadWait, timing.clock)
        let deadline = guestNow + wait
        restartCount = Task { [weak self, clockNow] in
            await previous?.value
            let lines: [ScreenText]?? =
                if let read {
                    try? await withDeadline(max(.zero, deadline - clockNow()), on: clock) { await read.value }
                } else {
                    .some(nil)
                }
            await self?.count(boot, lines.map { Self.screen($0) } ?? .unread)
            if case .none = lines, let read {
                await self?.recordLateStopCode(read)
            }
        }
    }

    private func recordLateStopCode(_ read: Task<[ScreenText]?, Never>) {
        let previous = lateStopCodes
        lateStopCodes = Task { [weak self] in
            await previous?.value
            if let code = await read.value.flatMap({ WindowsScreen.stopCode(in: $0) }) {
                await self?.record(.stopCodeShown(code))
            }
        }
    }

    private static func screen(_ lines: [ScreenText]?) -> GuestRestarts.Screen {
        guard let lines else { return .unread }
        if let code = WindowsScreen.stopCode(in: lines) { return .stopCode(code) }
        if WindowsScreen.updateWork(in: lines) != nil { return .updateWork }
        return .other
    }

    private func count(_ boot: GuestRestarts.Boot, _ screen: GuestRestarts.Screen) async {
        let inARow = restarts.count(boot, screen: screen)
        await record(.restarted(inARow: inARow))
        var code: WindowsStopCode?
        if case .stopCode(let shown) = screen {
            code = shown
            await record(.stopCodeShown(shown))
        }
        // Also during a stop that waits for Windows.
        if restarts.isLoop, !hasLetGo, !isForcingStop {
            var detail = Self.loopDetail(
                inARow, quickBoot: restarts.quickBoot, code: code, readsLate: installation == nil)
            // An imported Windows that never reached its agent and stops at 0x7B lacks the preparation (ADR-0117).
            if code?.code == AgentDisc.inaccessibleBootDevice, let spec = assignment?.spec,
                spec.guestToolsDisc != nil, spec.guestTools == true
            {
                detail += " " + AgentDisc.inaccessibleBootDeviceHint
            }
            await turnOffAsFailed(detail)
        }
    }

    // The stop code's name is read off the guest's screen, so only its number is named here; the stopCodeShown event
    // keeps the name (ADR-0102).
    static func loopDetail(_ inARow: Int, quickBoot: Duration, code: WindowsStopCode?, readsLate: Bool) -> String {
        "Windows restarted \(inARow) times in a row, each within \(quickBoot.spoken) of starting, so OSMates turned it "
            + "off. "
            + (code.map {
                "Its screen showed \($0.hex.map { "stop code \($0)" } ?? "a stop code"); vm events names it."
            }
                ?? (readsLate
                    ? "Its screen was not read yet; vm events shows its stop code once it is."
                    : "Its screen was not read in time."))
    }

    // A read that lands after a loop stopped the machine still reaches the events, except an installation's: its
    // creation's end gives the worker 10 seconds (ADR-0063).
    func finishRestartReads() async {
        guard forcedState == .failed else { return }
        await restartCount?.value
        guard installation == nil, let late = lateStopCodes else { return }
        _ = try? await withDeadline(timing.screenReadWait, on: timing.clock) { await late.value }
    }
}
