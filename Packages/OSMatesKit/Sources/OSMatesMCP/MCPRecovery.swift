import Foundation
import OSMatesDomain

// A failure as an MCP tool result (ADR-0104): the explanation's words, then a sentence per action that names the calls
// that run it, and the same under `error` in the structured content. An action no tool takes asks the person. The
// guest's words are marked in both forms, and each form stays within an error's bound (ADR-0102).
public enum MCPRecovery {
    public struct Call: Hashable, Sendable {
        public var tool: String
        public var arguments: [String: JSONValue]

        public init(tool: String, arguments: [String: JSONValue]) {
            self.tool = tool
            self.arguments = arguments
        }
    }

    // `trail` follows the action sentences, as what a call did not do after the failure.
    public static func result(
        _ explanation: Explanation, merging fields: [String: JSONValue] = [:], lead: HostText? = nil,
        trail: HostText? = nil
    )
        -> MCPToolResult
    {
        var text = lead.map { $0 + " " } ?? HostText()
        text += explanation.text
        for sentence in explanation.actions.compactMap(sentence(for:)) {
            text += " \(host: sentence)"
        }
        if let trail {
            text += " " + trail
        }
        var content = fields
        content["error"] = error(explanation)
        return MCPToolResult(
            content: [.text(GuestData.bounded(text, limit: GuestMarkup.errorLimit))],
            structuredContent: .object(content), isError: true)
    }

    // A check that failed keeps the tool's text and fields, and adds `error` with its evidence (ADR-0130).
    public static func checked(_ result: MCPToolResult, _ verification: Verification) -> MCPToolResult {
        guard verification.status == .failed else { return result }
        var checked = result
        checked.isError = true
        var fields = result.structuredContent?.objectValue ?? [:]
        fields["error"] = error(Explanation(problem: verification.evidence))
        checked.structuredContent = .object(fields)
        return checked
    }

    public static func error(_ explanation: Explanation) -> JSONValue {
        var error: [String: JSONValue] = [
            "message": .string(GuestData.bounded(explanation.text, limit: GuestMarkup.errorLimit)),
            "kind": .string(explanation.kind.rawValue),
            "actions": .array(explanation.actions.compactMap(structured)),
        ]
        if let code = explanation.code {
            error["code"] = .string(code)
        }
        return .object(error)
    }

    public static func calls(for action: RecoveryAction) -> (calls: [Call], needs: [String]) {
        switch action {
        case .start(let machine, let withoutNetwork, let queue):
            var arguments: [String: JSONValue] = ["name": .string(machine)]
            if withoutNetwork { arguments["network"] = false }
            if queue { arguments["queue"] = true }
            return ([Call(tool: "vm_start", arguments: arguments)], [])
        case .startFromDisk(let machine):
            return (
                [
                    Call(tool: "vm_stop", arguments: ["vm": .string(machine), "discard_memory": true]),
                    Call(tool: "vm_start", arguments: ["name": .string(machine)]),
                ], []
            )
        case .shutDown(let machine):
            return ([Call(tool: "vm_stop", arguments: ["vm": .string(machine)])], [])
        case .resumeCreation(let name, .machine?):
            return ([Call(tool: "vm_import", arguments: ["name": .string(name), "resume": true])], ["path"])
        case .resumeCreation(let name, let file):
            return (
                [Call(tool: "vm_create", arguments: ["name": .string(name), "resume": true])],
                file == nil ? [] : ["installation_media"]
            )
        case .delete(let name):
            return ([Call(tool: "vm_delete", arguments: ["vm": .string(name)])], [])
        case .signIn(let machine, let locked):
            var arguments: [String: JSONValue] = ["vm": .string(machine)]
            if locked { arguments["locked"] = true }
            return ([Call(tool: "vm_sign_in", arguments: arguments)], [])
        case .snapshotWithoutMemory(let machine):
            return ([Call(tool: "vm_snapshot", arguments: ["vm": .string(machine), "include_memory": false])], [])
        case .pushWorkspace(let machine):
            return ([Call(tool: "vm_workspace_push", arguments: ["vm": .string(machine)])], ["host_path"])
        case .captureScreen(let machine):
            return ([Call(tool: "screen_capture", arguments: ["vm": .string(machine)])], [])
        case .setPassword, .renewHostKey, .listImages, .openPage, .openLoginItems:
            return ([], [])
        }
    }

    // vm_create's description lists the images, so listing them is no step of its own here.
    static func sentence(for action: RecoveryAction) -> String? {
        let (calls, needs) = calls(for: action)
        guard !calls.isEmpty else {
            switch action {
            case .listImages: return nil
            case .openPage(let link): return "Ask the person to \(action.purpose): \(link.url.absoluteString)."
            case .openLoginItems:
                return "Ask the person to turn on OSMates in System Settings > General > Login Items & Extensions."
            default: return "Ask the person to \(action.purpose)."
            }
        }
        let steps = calls.enumerated().map { index, call in
            (index == 0 ? "call " : "then ") + "\(call.tool) with \(arguments(call.arguments))"
        }
        let giving = needs.isEmpty ? "" : ", giving \(needs.joined(separator: " and "))"
        let discards = action.discards.map { ", which discards \($0)" } ?? ""
        return "To \(action.purpose), \(steps.joined(separator: ", "))\(giving)\(discards)."
    }

    private static func structured(_ action: RecoveryAction) -> JSONValue? {
        if case .listImages = action { return nil }
        let (calls, needs) = calls(for: action)
        var fields: [String: JSONValue] = [
            "purpose": .string(action.purpose), "destructive": .bool(action.isDestructive),
            "calls": .array(calls.map { ["tool": .string($0.tool), "arguments": .object($0.arguments)] }),
            "needs": .array(needs.map(JSONValue.string)),
        ]
        if case .openPage(let link) = action {
            fields["url"] = .string(link.url.absoluteString)
        }
        return .object(fields)
    }

    private static func arguments(_ arguments: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(JSONValue.object(arguments))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
