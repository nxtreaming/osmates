import Foundation
import OSMatesDomain

// Every status `osmates` exits with (ADR-0130). `common` are any command's; a command declares the others it has.
public enum ExitStatus: String, CaseIterable, Hashable, Sendable {
    case success, failed, usage, wrongInput, temporary, interrupted
    case checkFailed, program, timedOut, ownFailure, signal, ssh
    // A custom executor stage's, which GitLab Runner chooses (ADR-0184).
    case gitLabRunner

    public static let common: [ExitStatus] = [.success, .failed, .usage, .wrongInput, .temporary, .interrupted]

    public var statuses: ClosedRange<Int32> {
        switch self {
        case .success: 0...0
        case .failed, .checkFailed: 1...1
        // sysexits(3): EX_USAGE, which ArgumentParser exits with; EX_DATAERR; EX_TEMPFAIL.
        case .usage: 64...64
        case .wrongInput: 65...65
        case .temporary: 75...75
        // As timeout(1): 124 for a program that ran out of time, 125 for the command's own failure (ADR-0071).
        case .timedOut: 124...124
        case .ownFailure: 125...125
        case .signal: (128 + GuestProcessLimits.signals.lowerBound)...(128 + GuestProcessLimits.signals.upperBound)
        case .interrupted: 130...130
        case .program, .ssh: 0...255
        case .gitLabRunner: 1...255
        }
    }

    // The status of a name with one; the first of a range.
    public var status: Int32 {
        statuses.lowerBound
    }

    // What `vm exec` and `osmates run` exit with once the program ended. exit(3) keeps 8 bits, so a status outside
    // them, as a Windows program's can be, exits 1 rather than what is left of it.
    public static func status(of exit: GuestProcessState) -> Int32 {
        if exit.timedOut { return timedOut.status }
        if let signal = exit.signal, GuestProcessLimits.signals.contains(signal) { return 128 + signal }
        guard let code = exit.exitCode, program.statuses.contains(code) else { return failed.status }
        return code
    }

    public var meaning: String {
        switch self {
        case .success: "The command did what it was asked."
        case .failed: "The command failed; with --json, standard error's last line is the error object."
        case .usage: "The command line is wrong, as ArgumentParser found before the command ran."
        case .wrongInput:
            "What was given is wrong, found while the command ran; the same command fails until it changes."
        case .temporary: "The same command can work later with nothing changed, as while an update finishes."
        case .interrupted: "Control-C cancelled what the command started."
        case .checkFailed: "The command printed its result, whose check failed."
        case .program:
            "The program's own status; one outside 0 to 255, as a Windows program's can be, exits 1, and vm exec "
                + "--json gives it whole."
        case .timedOut: "The program ran out of time."
        case .ownFailure: "The command failed, apart from the program it runs."
        case .signal: "128 plus the signal that ended the program, as the guest numbers it."
        case .ssh: "ssh's own status: the remote command's, or 255 when ssh failed."
        case .gitLabRunner:
            "GitLab Runner's BUILD_FAILURE_EXIT_CODE for a job's script that failed, or its SYSTEM_FAILURE_EXIT_CODE "
                + "for a failure of the Mac or the machine."
        }
    }
}
