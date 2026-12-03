import Foundation
import OSMatesDomain

// Errors only an agent's session gets. Their words name MCP's tools, which `osmates agent call <tool>` runs on the
// command line too (ADR-0104 point 2, ADR-0143).
public enum AgentSessionWords {
    static func notPermitted(_ denial: PermissionDenial) -> Explanation {
        let problem =
            switch denial.reason {
            case .profile(let profile):
                "This session's profile, \(profile.rawValue), does not allow \(denial.operation). The person sets each "
                    + "agent's profile in OSMates."
            case .personOnly:
                "\(denial.operation) is for the person only; ask them to do it in OSMates or with the osmates command."
            case .nothingToControl:
                "Taking \(denial.operation)'s lease needs permission to change it first; ask for what you need by "
                    + "calling the tool that does it."
            case .unidentifiedClient:
                "OSMates cannot tell which program runs this command, so it opens no agent session for it."
            case .sessionEnded:
                "This agent's session ended when its program exited."
            }
        let suggestion: String? =
            if case .unidentifiedClient = denial.reason {
                "Run it from your agent, or connect the agent over MCP."
            } else { nil }
        return Explanation(problem: problem, suggestion: suggestion)
    }

    // The question's window comes forward when OSMates does, so switching to it is what always works, whether or not
    // the client opened the link (ADR-0077 points 7 and 8).
    public static let answerInOSMates =
        "Ask the person to switch to OSMates on the Mac, where the question waits in its Agent Question window, then "
        + "call again with the same arguments once they answered."

    static func approvalPending(_ ticket: ApprovalTicket) -> Explanation {
        Explanation(
            problem: "OSMates is asking the person on the Mac whether to \(ticket.summary) (question \(ticket.id), "
                + "open until \(ticket.expiresAt.formatted(.iso8601))).",
            suggestion: answerInOSMates + allowingAhead(ticket), kind: .temporary)
    }

    // A 2026-07-28 client's decline or cancel: the question stays (ADR-0077 point 8).
    public static func linkNotOpened(_ ticket: ApprovalTicket) -> Explanation {
        Explanation(
            problem: "The link to OSMates' question was not opened. The question (\(ticket.id)) stays open in OSMates "
                + "on this Mac until \(ticket.expiresAt.formatted(.iso8601)).",
            suggestion: answerInOSMates + allowingAhead(ticket), kind: .temporary)
    }

    // What a client shows the person beside the question's link, which it may not open.
    public static func questionLink(_ ticket: ApprovalTicket) -> String {
        let ahead = commands(allowing: ticket).map {
            " Or let it go ahead without asking, in Terminal on the Mac: \($0)"
        }
        return "OSMates on this Mac asks whether to \(ticket.summary). Switch to OSMates to answer: the question waits "
            + "in its Agent Question window." + (ahead ?? "")
    }

    // A client nobody answers in, such as `claude -p` or `codex exec`, is told how the person lets it go ahead.
    private static func allowingAhead(_ ticket: ApprovalTicket) -> String {
        guard let commands = commands(allowing: ticket) else { return "" }
        return " Or the person allows you ahead by running this themselves on the Mac: " + commands
    }

    private static func commands(allowing ticket: ApprovalTicket) -> String? {
        ticket.allowAhead.map { GrantRequest.allowing($0).map(command(granting:)).joined(separator: " && ") }
    }

    // Each request's folders share one mode.
    private static func command(granting request: GrantRequest) -> String {
        let target =
            switch request.target {
            case .machine(let name): ["--vm", name]
            case .newMachines: ["--new-machines"]
            }
        let folders = request.folders.flatMap { ["--folder", $0.path] }
        let readOnly = request.folders.first?.readOnly == true ? ["--read-only"] : []
        return ShellWords.command(
            ["osmates", "agents", "allow", request.client] + target
                + ["--scope", request.scopes.sorted().map(\.rawValue).joined(separator: ",")] + folders + readOnly
                + ["--for", request.duration.rawValue])
    }

    static func approvalRefused(_ summary: String, until: Date) -> Explanation {
        Explanation(
            problem: "The person did not allow you to \(summary). OSMates does not ask again before "
                + "\(until.formatted(.iso8601)).",
            suggestion: "Ask the person in your conversation instead.")
    }

    static func approvalExpired(_ summary: String) -> Explanation {
        Explanation(
            problem: "Nobody answered whether to \(summary) within 10 minutes.",
            suggestion: "Call again to ask once more.", kind: .temporary)
    }

    static func controlHeld(by holder: String, until: Date) -> Explanation {
        Explanation(
            problem: "\(holder) drives this machine until \(until.formatted(.iso8601)).",
            suggestion: "Wait with control_acquire and wait_seconds, or ask the person.", kind: .temporary)
    }

    static func controlPausedByPerson(_ machine: String, since: Date, interruptedInput: Bool) -> Explanation {
        guard !interruptedInput else {
            return Explanation(
                problem: "The person took control of “\(machine)” at \(ServiceError.clock(since)); this action stopped "
                    + "part way, and the keys and buttons it held were let go.")
        }
        return Explanation(
            problem: "The person took control of “\(machine)” at \(ServiceError.clock(since)) and paused this session. "
                + "Keys and buttons this session held were let go. Input and changes are refused until they choose "
                + "Resume Agent; reading the screen, files and events still works.",
            suggestion: "Wait for controlResumed with vm_events, then take a screenshot before acting again.",
            kind: .temporary)
    }

    static func controlEnded(_ machine: String, interruptedInput: Bool) -> Explanation {
        Explanation(
            problem: interruptedInput
                ? "This session's lease of “\(machine)” ended while this action ran: it stopped part way, and the "
                    + "keys and buttons it held were let go."
                : "This session's lease of “\(machine)” ended as it started, before this action reached the guest.",
            suggestion: "vm_events says why the lease ended.")
    }

    static func controlRefusedForMicrophone(_ machine: String) -> Explanation {
        Explanation(
            problem:
                "“\(machine)” records from the Mac's microphone in this run, or in the run its saved memory resumes, so "
                + "no agent may drive it.",
            suggestion:
                "Ask the person to turn its microphone off, then restart it, or start it from its disk if it is "
                + "suspended; reading the screen, files and events still works.")
    }

    static func notThisSessionsProcess(_ process: String) -> Explanation {
        Explanation(problem: "Process \(process) was not started by this session.")
    }

    static func notThisSessionsJob(_ job: String) -> Explanation {
        Explanation(problem: "Job \(job) was not started by this session.")
    }
}
