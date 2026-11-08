import Foundation
import OSMatesApplication
import OSMatesDomain

// Nothing here answers a question: only OSMates' sheet allows (ADR-0077 points 8 and 9).
extension VirtualMachineToolbox {
    static let approvalWait = Duration.seconds(25)

    static func approvalMessage(_ ticket: ApprovalTicket) -> String {
        "OSMates asks the person on this Mac whether to \(ticket.summary). The link shows the question in OSMates, "
            + "where only the person answers it."
    }

    // A client that takes URL elicitation is given the link; any other waits up to wait_seconds for the answer.
    func ask(
        _ ticket: ApprovalTicket, _ name: String, _ arguments: [String: JSONValue], _ context: MCPCallContext
    ) async -> MCPToolOutcome {
        switch context.elicitation {
        case .inputRequest:
            return .inputRequired(
                MCPInputRequired(
                    url: ticket.url, message: Self.approvalMessage(ticket), requestState: ticket.id.description))
        case .urlError:
            let access = access
            return .urlElicitationRequired(
                MCPURLElicitation(
                    id: ticket.id.description, url: ticket.url, message: Self.approvalMessage(ticket),
                    completion: {
                        while case .pending? = try? await access?.waitForApproval(ticket.id, waiting: .seconds(30)) {}
                    }))
        case .unsupported:
            let wait = Duration.seconds((try? Self.waitSeconds(arguments)) ?? Self.defaultWait)
            return await answered(ticket.id, name, arguments, context, waiting: wait, pending: ticket)
        }
    }

    // A 2026-07-28 client's retry, with the state the question gave it.
    func retry(_ name: String, _ arguments: [String: JSONValue], _ context: MCPCallContext, state: String) async
        -> MCPToolOutcome
    {
        guard let id = ApprovalID(state) else {
            return .result(
                .failure(
                    Explanation(problem: "The retry's requestState names no question of OSMates.", kind: .wrongInput)))
        }
        if let action = context.inputResponses[MCPInputRequired.key]?["action"]?.stringValue, action != "accept" {
            return await notOpened(id, name, arguments, context)
        }
        return await answered(id, name, arguments, context, waiting: Self.approvalWait, pending: nil)
    }

    // A decline or a cancel only means the link was not opened. A client nobody answers in, such as `claude -p`,
    // cancels it at once, so the question's own words say how the person lets the client go ahead.
    private func notOpened(
        _ id: ApprovalID, _ name: String, _ arguments: [String: JSONValue], _ context: MCPCallContext
    ) async -> MCPToolOutcome {
        if case .pending(let ticket)? = try? await access?.waitForApproval(id, waiting: .zero) {
            return .result(.failure(AgentSessionWords.linkNotOpened(ticket)))
        }
        return await answered(id, name, arguments, context, waiting: .zero, pending: nil)
    }

    private func answered(
        _ id: ApprovalID, _ name: String, _ arguments: [String: JSONValue], _ context: MCPCallContext,
        waiting wait: Duration, pending ticket: ApprovalTicket?
    ) async -> MCPToolOutcome {
        guard let access else { return .result(.failure(Self.pending(ticket, id))) }
        let outcome: ApprovalOutcome
        do {
            outcome = try await access.waitForApproval(id, waiting: wait)
        } catch {
            return .result(.failure(Explanation(error)))
        }
        var plain = context
        plain.requestState = nil
        plain.inputResponses = [:]
        switch outcome {
        case .allowed where Task.isCancelled:
            return .result(.failure(Explanation(CancellationError())))
        case .allowed:
            return await run(name, arguments, plain, asking: context.elicitation != .unsupported)
        case .pending(let current) where context.elicitation == .inputRequest:
            return .inputRequired(
                MCPInputRequired(url: nil, message: Self.approvalMessage(current), requestState: id.description))
        case .pending(let current):
            return .result(.failure(Self.pending(current, id)))
        case .denied:
            return .result(
                .failure(
                    Explanation(
                        code: ServiceError.EncodedCase.approvalRefused.rawValue,
                        problem: "The person did not allow it. OSMates does not ask again about it for 10 minutes.",
                        suggestion: "Ask the person in your conversation instead.")))
        case .expired:
            return .result(
                .failure(
                    Explanation(
                        code: ServiceError.EncodedCase.approvalExpired.rawValue,
                        problem: "Nobody answered within 10 minutes.",
                        suggestion: "Call again with the same arguments to ask again.", kind: .temporary)))
        }
    }

    // The ticket's words when the call has it; a retry knows only the question's id.
    static func pending(_ ticket: ApprovalTicket?, _ id: ApprovalID) -> Explanation {
        guard let ticket else {
            return Explanation(
                code: ServiceError.EncodedCase.approvalPending.rawValue,
                problem: "OSMates is asking the person on the Mac (question \(id)).",
                suggestion: "Call again with the same arguments once they answered.", kind: .temporary)
        }
        return ServiceError.approvalPending(ticket).explanation
    }

    func acquireControl(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        let minutes = arguments["minutes"]?.intValue
        if let minutes, !MachineLease.minutes.contains(minutes) {
            throw ToolError("minutes must be between 1 and 240.")
        }
        let wait = arguments["wait_seconds"]?.intValue ?? 0
        guard (0...Self.maximumWait).contains(wait) else {
            throw ToolError("wait_seconds is at most \(Self.maximumWait).")
        }
        let lease = try await service.acquireControl(of: name, minutes: minutes, waiting: .seconds(wait))
        return MCPToolResult(
            content: [
                .text(
                    "This session drives \(name) until \(lease.expiresAt.formatted(.iso8601)); each call of yours "
                        + "renews it, and control_release gives it back. The person can pause you from the machine's "
                        + "window, and closing the Mac's lid or a low battery still puts the Mac to sleep.")
            ],
            structuredContent: try JSONValue(encoding: lease))
    }

    func releaseControl(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let name = try Self.string(arguments, "vm")
        try await service.releaseControl(of: name)
        return MCPToolResult(
            content: [.text("This session no longer drives \(name).")], structuredContent: ["vm": .string(name)])
    }

    // What this client may do with each machine, for vm_list.
    func accessLines(for machines: [VirtualMachineStatus]) async -> [VirtualMachineID: String] {
        guard let access, let granted = try? await access.machineAccess() else { return [:] }
        var lines: [VirtualMachineID: String] = [:]
        for machine in machines {
            let line = granted.first { $0.machine == machine.id }?.summary ?? MachineAccess(machine: machine.id).summary
            lines[machine.id] = "you may: " + line + (machine.control.map { "; \($0.summary)" } ?? "")
        }
        return lines
    }
}
