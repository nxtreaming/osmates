import Foundation
import OSMatesApplication
import OSMatesDomain

// A stop through osmatesd ends the worker, so that agent-driven stops leave no windows behind (ADR-0048).
public enum StopPolicy {
    // What Force Stop's alert warns of (ADR-0060).
    public enum ForceStopWarning: Sendable {
        case powerCut
        // Windows has taken the shutdown and has not finished it.
        case shutdown
        // Windows' screen shows its update work.
        case updates
    }

    // How the worker answers a Quit: refused while the stop waits for Windows, else once the machine has stopped.
    public enum QuitReply: Sendable {
        case cancel
        case later
    }

    // `isTerminating`: osmatesd asked the worker to end, or the person quit it. A machine that still runs after its run
    // ended, as one still starting, ends with the worker's process, window and all (ADR-0078).
    public static func keepsWindow(
        isTerminating: Bool, windowIsVisible: Bool, traits: MachineTraits, machineIsRunning: Bool
    ) -> Bool {
        !machineIsRunning && !isTerminating && windowIsVisible && traits.canStartAgain
    }

    public static func forceStopWarning(_ report: MachineReport) -> ForceStopWarning {
        forceStopWarning(report.shutdownWait)
    }

    public static func forceStopWarning(_ wait: ShutdownWait?) -> ForceStopWarning {
        switch wait?.work {
        case .installingUpdates: .updates
        case .shuttingDown: .shutdown
        case nil: .powerCut
        }
    }

    public static func quitReply(_ report: MachineReport) -> QuitReply {
        report.state == .stopping && report.shutdownWait != nil ? .cancel : .later
    }
}
