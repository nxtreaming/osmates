import Foundation
import OSMatesDomain
import Testing

// What the worker keeps of Windows' stop and update screens, as Vision reads them (ADR-0060).
@Suite struct WindowsScreenTests {
    static func lines(_ texts: String...) -> [ScreenText] {
        texts.map { ScreenText(text: $0, confidence: 1, x: 0, y: 0, width: 100, height: 20) }
    }

    @Test func readsAStopCode() {
        let screen = Self.lines(
            "Your device ran into a problem and needs to restart. We'll restart for you.",
            "Stop code: PHASE1_INITIALIZATION_FAILED (0x32)")

        let code = WindowsScreen.stopCode(in: screen)

        #expect(code == WindowsStopCode(name: "PHASE1_INITIALIZATION_FAILED", code: 0x32))
        #expect(code?.description == "Stop code: PHASE1_INITIALIZATION_FAILED (0x32)")
    }

    @Test func readsSpacesForUnderscoresAndAnyCaseOfHex() {
        let code = WindowsScreen.stopCode(in: Self.lines("Stop code: INACCESSIBLE BOOT DEVICE (0x7b)"))

        #expect(code == WindowsStopCode(name: "INACCESSIBLE_BOOT_DEVICE", code: 0x7B))
        #expect(code?.description == "Stop code: INACCESSIBLE_BOOT_DEVICE (0x7B)")
    }

    @Test func keepsTheCodeOfANameItCannotRead() {
        let long = String(repeating: "A", count: 65)

        #expect(
            WindowsScreen.stopCode(in: Self.lines("Stop code: \(long) (0x32)")) == WindowsStopCode(code: 0x32))
        #expect(
            WindowsScreen.stopCode(in: Self.lines("stop code PHASE1_iNIT garbage (0x32)"))
                == WindowsStopCode(code: 0x32))
        #expect(
            WindowsScreen.stopCode(in: Self.lines("Stop code: CRITICAL_PROCESS_DIED"))
                == WindowsStopCode(name: "CRITICAL_PROCESS_DIED"))
    }

    @Test func findsNothingWithoutAStopCodeLine() {
        #expect(WindowsScreen.stopCode(in: Self.lines("Choose an option", "Troubleshoot")) == nil)
        #expect(WindowsScreen.stopCode(in: Self.lines("Stop code: see below (0x123456789)")) == nil)
        #expect(WindowsScreen.stopCode(in: Self.lines("Stop code: see below (0x3\u{FF12})")) == nil, "a fullwidth 2")
        #expect(WindowsScreen.stopCode(in: Self.lines("Stop code: see below (0x+F)")) == nil)
        #expect(WindowsScreen.stopCode(in: Self.lines("Stop code: see below (0x-0)")) == nil)
        #expect(WindowsScreen.stopCode(in: []) == nil)
    }

    @Test func readsUpdateWorkWithItsPercent() {
        #expect(
            WindowsScreen.updateWork(in: Self.lines("Working on updates 19%", "Don't turn off your computer"))
                == .init(percent: 19))
        #expect(
            WindowsScreen.updateWork(in: Self.lines("Working on updates", "19% complete")) == .init(percent: 19))
        #expect(
            WindowsScreen.updateWork(in: Self.lines("Configuring Windows updates", "100% complete"))
                == .init(percent: 100))
        #expect(
            WindowsScreen.updateWork(in: Self.lines("Working on updates", "30%", "Please keep your computer on."))
                == .init(percent: 30))
        // Windows 11 26H2's shutdown, as P1 read it (ADR-0060).
        #expect(
            WindowsScreen.updateWork(in: Self.lines("You\u{2019}re 30% there.", "Please keep your computer on."))
                == .init(percent: 30))
    }

    @Test func readsUpdateWorkWithoutAPercent() {
        #expect(WindowsScreen.updateWork(in: Self.lines("Don\u{2019}t turn off your PC")) == .init(percent: nil))
        #expect(WindowsScreen.updateWork(in: Self.lines("Do not turn off your device")) == .init(percent: nil))
        #expect(WindowsScreen.updateWork(in: Self.lines("Working on updates 130%")) == .init(percent: nil))
    }

    // Windows RE and BitLocker's recovery screens are no update work.
    @Test func findsNoUpdateWorkOnOtherScreens() {
        #expect(WindowsScreen.updateWork(in: Self.lines("Choose an option", "Continue", "Troubleshoot")) == nil)
        #expect(WindowsScreen.updateWork(in: Self.lines("Preparing Automatic Repair")) == nil)
        #expect(WindowsScreen.updateWork(in: Self.lines("BitLocker recovery", "Enter the recovery key")) == nil)
        #expect(WindowsScreen.updateWork(in: Self.lines("45% complete")) == nil)
    }
}

@Suite struct GuestRestartsTests {
    let start = ContinuousClock.now

    func started() -> GuestRestarts {
        var restarts = GuestRestarts()
        restarts.machineStarted(at: start)
        return restarts
    }

    func at(_ seconds: Int) -> ContinuousClock.Instant {
        start + .seconds(seconds)
    }

    @discardableResult
    func restart(_ restarts: inout GuestRestarts, at seconds: Int, screen: GuestRestarts.Screen) -> Int {
        let boot = restarts.endBoot(at: at(seconds))
        return restarts.count(boot, screen: screen)
    }

    @Test func fiveQuickRestartsWithoutAnAgentAreALoop() {
        var restarts = started()

        for second in [20, 40, 60, 80] {
            restart(&restarts, at: second, screen: .unread)
        }
        #expect(restarts.inARow == 4 && !restarts.isLoop)
        restart(&restarts, at: 100, screen: .other)

        #expect(restarts.inARow == 5 && restarts.isLoop)
    }

    @Test func aBootTheAgentAnsweredInBreaksTheRun() {
        var restarts = started()
        restart(&restarts, at: 20, screen: .unread)
        restarts.agentAnswered()

        #expect(restart(&restarts, at: 40, screen: .other) == 0)
        #expect(restart(&restarts, at: 60, screen: .unread) == 1)
    }

    @Test func aStopCodeCountsAfterTheAgentAnswered() {
        var restarts = started()
        restarts.agentAnswered()

        #expect(restart(&restarts, at: 30, screen: .stopCode(WindowsStopCode(code: 0x7B))) == 1)
    }

    @Test func updateWorkBreaksTheRun() {
        var restarts = started()
        restart(&restarts, at: 20, screen: .unread)

        #expect(restart(&restarts, at: 40, screen: .updateWork) == 0)
    }

    @Test func aBootOfThreeMinutesBreaksTheRun() {
        var restarts = started()
        restart(&restarts, at: 20, screen: .unread)

        #expect(restart(&restarts, at: 200, screen: .stopCode(WindowsStopCode(code: 0x32))) == 0)
        #expect(restart(&restarts, at: 379, screen: .unread) == 1)
    }

    @Test func aStartBeginsAgain() {
        var restarts = started()
        restart(&restarts, at: 20, screen: .unread)
        restarts.machineStarted(at: at(30))

        #expect(restarts.inARow == 0)
    }

    // The screen of a restart is read after later ones may have happened.
    @Test func judgesABootOnceItsScreenIsRead() {
        var restarts = started()
        let first = restarts.endBoot(at: at(20))
        restarts.agentAnswered()
        let second = restarts.endBoot(at: at(500))

        #expect(restarts.count(first, screen: .unread) == 1)
        #expect(restarts.count(second, screen: .unread) == 0)
    }
}

@Suite struct ShutdownWaitTests {
    @Test func travelsAsJSON() throws {
        let wait = ShutdownWait(
            work: .installingUpdates, percent: 19, since: Date(timeIntervalSince1970: 1_792_200_000))
        let status = VirtualMachineStatus(
            id: VirtualMachineID(), name: "win", state: .stopping, shutdownWait: wait)

        let decoded = try JSONDecoder().decode(VirtualMachineStatus.self, from: JSONEncoder().encode(status))

        #expect(decoded.shutdownWait == wait)
    }

    @Test func namesRestartsAndStopCodesInEvents() {
        #expect(VirtualMachineEvent.Kind.restarted(inARow: nil).description == "the guest restarted")
        #expect(
            VirtualMachineEvent.Kind.restarted(inARow: 3).description
                == "the guest restarted (3 quick restarts in a row)")
        #expect(
            VirtualMachineEvent.Kind.stopCodeShown(WindowsStopCode(name: "INACCESSIBLE_BOOT_DEVICE", code: 0x7B))
                .description
                == "Windows' screen showed Stop code: INACCESSIBLE_BOOT_DEVICE (0x7B) before it restarted")
    }
}
