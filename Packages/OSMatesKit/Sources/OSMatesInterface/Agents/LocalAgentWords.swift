import Foundation
import OSMatesDomain
import OSMatesPresentation

// The Agent window's words and symbols (ADR-0200). The agent's own text shows as it wrote it, with its control, bidi
// and hidden characters escaped, never as OSMates' words.
public enum LocalAgentWords {
    public static func windowTitle(machine: String?) -> String {
        guard let machine else { return String(localized: "Agent", bundle: .module) }
        return String(localized: "Agent for “\(machine)”", bundle: .module)
    }

    public static func agentText(_ text: String) -> String {
        GuestText.escapedBlock(text)
    }

    // Markdown's inline styles, without links: nothing the agent wrote opens by a click.
    public static func message(_ text: String) -> AttributedString {
        let escaped = GuestText.escapedBlock(text)
        guard
            var styled = try? AttributedString(
                markdown: escaped, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(escaped) }
        for run in styled.runs where run.link != nil {
            styled[run.range].link = nil
        }
        return styled
    }

    @MainActor
    public static func agentName(_ model: LocalAgentModel) -> String {
        model.program?.name ?? String(localized: "the agent", bundle: .module)
    }

    public static func kindSymbol(_ kind: LocalAgentToolCall.Kind) -> String {
        switch kind {
        case .read: "doc.text"
        case .edit: "pencil"
        case .delete: "trash"
        case .move: "arrow.right.doc.on.clipboard"
        case .search: "magnifyingglass"
        case .execute: "terminal"
        case .think: "brain"
        case .fetch: "arrow.down.circle"
        case .switchMode: "arrow.triangle.2.circlepath"
        case .other: "wrench.and.screwdriver"
        }
    }

    public static func status(_ status: LocalAgentToolCall.Status) -> String {
        switch status {
        case .pending: String(localized: "Waiting", bundle: .module)
        case .inProgress: String(localized: "Working", bundle: .module)
        case .completed: String(localized: "Done", bundle: .module)
        case .failed: String(localized: "Didn’t Work", bundle: .module)
        case .cancelled: String(localized: "Cancelled", bundle: .module)
        }
    }

    public static func statusSymbol(_ status: LocalAgentToolCall.Status) -> String {
        switch status {
        case .pending: "clock"
        case .inProgress: "ellipsis.circle"
        case .completed: "checkmark.circle"
        case .failed: "xmark.octagon.fill"
        case .cancelled: "slash.circle"
        }
    }

    public static func planStatus(_ status: LocalAgentPlanEntry.Status) -> String {
        switch status {
        case .pending: String(localized: "To Do", bundle: .module)
        case .inProgress: String(localized: "In Progress", bundle: .module)
        case .completed: String(localized: "Done", bundle: .module)
        }
    }

    public static func planSymbol(_ status: LocalAgentPlanEntry.Status) -> String {
        switch status {
        case .pending: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .completed: "checkmark.circle"
        }
    }

    public static func priority(_ priority: LocalAgentPlanEntry.Priority) -> String {
        switch priority {
        case .high: String(localized: "High priority", bundle: .module)
        case .medium: String(localized: "Medium priority", bundle: .module)
        case .low: String(localized: "Low priority", bundle: .module)
        }
    }

    // What the agent asks to do, from the kind of its call, as the question's title.
    public static func question(agent: String, kind: LocalAgentToolCall.Kind?) -> String {
        switch kind {
        case .read: String(localized: "“\(agent)” wants to read files", bundle: .module)
        case .edit: String(localized: "“\(agent)” wants to change files", bundle: .module)
        case .delete: String(localized: "“\(agent)” wants to delete files", bundle: .module)
        case .move: String(localized: "“\(agent)” wants to move files", bundle: .module)
        case .search: String(localized: "“\(agent)” wants to search", bundle: .module)
        case .execute: String(localized: "“\(agent)” wants to run a command", bundle: .module)
        case .fetch: String(localized: "“\(agent)” wants to fetch data", bundle: .module)
        case .switchMode: String(localized: "“\(agent)” wants to change how it works", bundle: .module)
        case .think, .other, nil: String(localized: "“\(agent)” wants to use a tool", bundle: .module)
        }
    }

    public static func option(_ kind: LocalAgentPermission.Option.Kind) -> String {
        switch kind {
        case .allowOnce: String(localized: "Allow Once", bundle: .module)
        case .allowAlways: String(localized: "Always Allow", bundle: .module)
        case .rejectOnce: String(localized: "Don’t Allow", bundle: .module)
        case .rejectAlways: String(localized: "Never Allow", bundle: .module)
        }
    }

    public static func stopReason(_ reason: LocalAgentStopReason) -> String {
        switch reason {
        case .endTurn: String(localized: "The agent finished.", bundle: .module)
        case .cancelled: String(localized: "You stopped the agent.", bundle: .module)
        case .maxTokens: String(localized: "The agent ran out of room for its answer.", bundle: .module)
        case .maxTurnRequests:
            String(localized: "The agent reached its limit of steps for one request.", bundle: .module)
        case .refusal: String(localized: "The agent refused to go on.", bundle: .module)
        case .other(let reason): String(localized: "The agent ended its turn: \(agentText(reason)).", bundle: .module)
        }
    }

    public static func failure(_ failure: LocalAgentFailure, agent: String) -> (problem: String, suggestion: String?) {
        switch failure {
        case .cannotStart(_, let reason):
            (
                String(localized: "“\(agent)” didn’t start: \(reason)", bundle: .module),
                String(localized: "Check that the program runs in Terminal, or choose another one.", bundle: .module)
            )
        case .unsupportedProtocol(let version):
            (
                String(
                    localized: "“\(agent)” speaks another version of the Agent Client Protocol (\(version)).",
                    bundle: .module),
                String(localized: "Use a version of the agent that speaks version 1.", bundle: .module)
            )
        case .needsSignIn:
            (
                String(localized: "“\(agent)” isn’t signed in.", bundle: .module),
                String(
                    localized: "Sign in to the agent in Terminal the way its own guide says, then start it again.",
                    bundle: .module)
            )
        case .refused(let message):
            (String(localized: "“\(agent)” said: \(agentText(message))", bundle: .module), nil)
        case .quit(let exit):
            (quit(agent: agent, exit: exit), nil)
        case .unexpectedReply, .noAnswer:
            (
                String(localized: "“\(agent)” didn’t answer as the Agent Client Protocol asks.", bundle: .module),
                String(localized: "Update the agent, then start it again.", bundle: .module)
            )
        case .busy:
            (String(localized: "“\(agent)” is still working.", bundle: .module), nil)
        case .unsupported:
            (String(localized: "“\(agent)” can’t open past conversations.", bundle: .module), nil)
        }
    }

    public static func quit(agent: String, exit: LocalAgentExit) -> String {
        if let signal = exit.signal {
            return String(localized: "“\(agent)” quit on signal \(Int(signal)).", bundle: .module)
        }
        if let status = exit.status, status != 0 {
            return String(localized: "“\(agent)” quit with status \(Int(status)).", bundle: .module)
        }
        return String(localized: "“\(agent)” quit.", bundle: .module)
    }
}
