import Foundation
import OSMatesApplication
import OSMatesDomain

// What a worker's Quit does: the person's asks before it turns the machine off, unless the setting says what to do,
// and macOS's at a logout, restart or shutdown never asks (ADR-0091).
public enum QuitPolicy {
    // The plan from the report alone, or what it needs the refusal for; macOS's plan never needs it.
    public static func draft(_ report: MachineReport?, choice: QuitChoice, origin: QuitOrigin) -> QuitDraft {
        guard let report, !report.state.isFinal else { return .plan(.now) }
        if report.isSuspending {
            return .plan(.run(origin == .person ? .suspend : .suspendElseShutDown))
        }
        if report.state == .stopping {
            return .plan(origin == .macOS && report.shutdownWait != nil ? .refuse : .run(.shutDown))
        }
        switch origin {
        case .macOS:
            return .plan(.run(choice == .shutDown ? .shutDown : .suspendElseShutDown))
        case .person:
            if let held = report.pauseReason, !held.letsTheGuestShutDown {
                return .needsRefusal(heldBy: held)
            }
            return choice == .shutDown ? .plan(.run(.shutDown)) : .needsRefusal(heldBy: nil)
        }
    }

    public static func plan(
        _ report: MachineReport?, refusal: SuspendRefusal?, choice: QuitChoice, origin: QuitOrigin
    ) -> QuitPlan {
        switch (draft(report, choice: choice, origin: origin), refusal) {
        case (.plan(let plan), _): plan
        case (.needsRefusal(heldBy: let held?), _): .ask(.shutDown(refusal ?? .held(held), cutsPower: true))
        case (.needsRefusal(heldBy: nil), nil): choice == .suspend ? .run(.suspend) : .ask(.suspendOrShutDown)
        case (.needsRefusal(heldBy: nil), let refusal?): .ask(.shutDown(refusal, cutsPower: false))
        }
    }

    // One quit at a time: macOS's takes over a question, and joins the person's action under way.
    public static func arrival(_ origin: QuitOrigin, during progress: QuitProgress) -> QuitArrival {
        switch (progress, origin) {
        case (.idle, .person): .planForPerson
        case (.idle, .macOS), (.acting, .macOS): .planForMacOS(closesQuestion: false)
        case (.asking, .macOS): .planForMacOS(closesQuestion: true)
        case (.asking, .person): .bringQuestionForward
        case (.acting, .person), (.macOSQuit, _): .cancel
        }
    }

    // A logout does not wait for Windows' servicing; the worker quits once the guest powered off (ADR-0060).
    public static func refusesPendingQuit(_ report: MachineReport) -> Bool {
        report.state == .stopping && report.shutdownWait != nil
    }
}

public enum QuitChoice: String, CaseIterable, Sendable {
    case ask
    case suspend
    case shutDown
}

public enum QuitOrigin: Sendable {
    // The menu, ⌘Q, the Dock or another process.
    case person
    // A logout, restart or shutdown of the Mac.
    case macOS
}

public enum QuitQuestion: Hashable, Sendable {
    case suspendOrShutDown
    // For a machine that cannot suspend now; `cutsPower` when its stop turns it off at once (ADR-0049 point 5).
    case shutDown(SuspendRefusal, cutsPower: Bool)
}

public enum QuitDraft: Hashable, Sendable {
    case plan(QuitPlan)
    // The person's quit of a machine that starts, runs or is paused; `heldBy` a hold whose stop cuts power, which asks
    // whatever the choice.
    case needsRefusal(heldBy: PauseReason?)
}

public enum QuitPlan: Hashable, Sendable {
    // Nothing runs, so the worker quits.
    case now
    case refuse
    case ask(QuitQuestion)
    case run(QuitWay)
}

public enum QuitProgress: Sendable {
    case idle
    case asking
    // The person's Suspend or Shut Down runs.
    case acting
    // macOS's quit waits for its reply.
    case macOSQuit
}

public enum QuitArrival: Hashable, Sendable {
    case planForPerson
    case planForMacOS(closesQuestion: Bool)
    case bringQuestionForward
    case cancel
}
