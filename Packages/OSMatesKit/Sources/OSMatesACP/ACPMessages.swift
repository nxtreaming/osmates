import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

// ACP v1's shapes, read from and written to JSON values (https://agentclientprotocol.com/protocol/v1/schema.md).
// Anything the panel does not show is left out; a value of the wrong type reads as absent.
enum ACPMessages {
    static let protocolVersion = 1
    // A tool's input as the panel shows it.
    static let maximumInputBytes = 4 << 10

    static func initialize(clientVersion: String) -> JSONValue {
        [
            "protocolVersion": .number(Double(protocolVersion)),
            "clientCapabilities": [
                "fs": ["readTextFile": false, "writeTextFile": false],
                "terminal": false,
            ],
            "clientInfo": ["name": "osmates", "title": "OSMates", "version": .string(clientVersion)],
        ]
    }

    static func info(_ result: JSONValue) throws(LocalAgentFailure) -> LocalAgentInfo {
        guard let version = result["protocolVersion"]?.intValue else {
            throw .unexpectedReply(method: "initialize")
        }
        guard version == protocolVersion else { throw .unsupportedProtocol(version) }
        let capabilities = result["agentCapabilities"]
        let sessions = capabilities?["sessionCapabilities"]
        let agent = result["agentInfo"]
        return LocalAgentInfo(
            name: agent?["title"]?.stringValue ?? agent?["name"]?.stringValue,
            version: agent?["version"]?.stringValue,
            canLoadSessions: capabilities?["loadSession"]?.boolValue == true,
            canResumeSessions: sessions?["resume"]?.objectValue != nil,
            canListSessions: sessions?["list"]?.objectValue != nil,
            canCloseSessions: sessions?["close"]?.objectValue != nil,
            signInMethods: result["authMethods"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? [])
    }

    static func session(
        _ id: LocalAgentSessionID?, folder: String, servers: [LocalAgentServer]
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "cwd": .string(folder),
            "mcpServers": .array(
                servers.map { server in
                    [
                        "name": .string(server.name), "command": .string(server.command),
                        "args": .array(server.arguments.map(JSONValue.string)), "env": [],
                    ]
                }),
        ]
        if let id {
            params["sessionId"] = .string(id.rawValue)
        }
        return .object(params)
    }

    static func prompt(_ prompt: LocalAgentPrompt, in session: LocalAgentSessionID) -> JSONValue {
        var blocks: [JSONValue] = [["type": "text", "text": .string(prompt.text)]]
        for link in prompt.links {
            blocks.append(["type": "resource_link", "uri": .string(link.uri), "name": .string(link.name)])
        }
        return ["sessionId": .string(session.rawValue), "prompt": .array(blocks)]
    }

    static func summaries(_ result: JSONValue) -> (sessions: [LocalAgentSessionSummary], next: String?) {
        let sessions = (result["sessions"]?.arrayValue ?? []).compactMap { info -> LocalAgentSessionSummary? in
            guard let id = info["sessionId"]?.stringValue, let folder = info["cwd"]?.stringValue else { return nil }
            return LocalAgentSessionSummary(
                id: LocalAgentSessionID(id), folder: folder, title: info["title"]?.stringValue,
                updated: info["updatedAt"]?.stringValue.flatMap(date))
        }
        return (sessions, result["nextCursor"]?.stringValue)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    // `session/update`'s update; nil for kinds the panel does not show.
    static func update(_ update: JSONValue) -> LocalAgentUpdate? {
        let message = update["messageId"]?.stringValue
        switch update["sessionUpdate"]?.stringValue {
        case "user_message_chunk": return text(update["content"]).map { .userText($0, message: message) }
        case "agent_message_chunk": return text(update["content"]).map { .agentText($0, message: message) }
        case "agent_thought_chunk": return text(update["content"]).map { .thought($0, message: message) }
        case "tool_call":
            guard let call = toolCall(update) else { return nil }
            return .toolCall(LocalAgentToolCall(call))
        case "tool_call_update": return toolCall(update).map(LocalAgentUpdate.toolCallUpdate)
        case "plan":
            return .plan((update["entries"]?.arrayValue ?? []).compactMap(planEntry))
        case "session_info_update":
            guard let title = update["title"] else { return nil }
            return .title(title.stringValue)
        default: return nil
        }
    }

    static func toolCall(_ value: JSONValue?) -> LocalAgentToolCall.Update? {
        guard let value, let id = value["toolCallId"]?.stringValue else { return nil }
        return LocalAgentToolCall.Update(
            id: id, title: value["title"]?.stringValue,
            kind: value["kind"]?.stringValue.map { LocalAgentToolCall.Kind(rawValue: $0) ?? .other },
            status: value["status"]?.stringValue.flatMap(LocalAgentToolCall.Status.init(rawValue:)),
            content: value["content"]?.arrayValue.map { $0.compactMap(toolContent) },
            locations: value["locations"]?.arrayValue.map { locations in
                locations.compactMap { location in
                    location["path"]?.stringValue.map {
                        LocalAgentToolCall.Location(path: $0, line: location["line"]?.intValue)
                    }
                }
            },
            input: value["rawInput"].flatMap(inputText))
    }

    static func permission(_ params: JSONValue, id: Int) -> LocalAgentPermission? {
        guard let session = params["sessionId"]?.stringValue, let call = toolCall(params["toolCall"]),
            let options = params["options"]?.arrayValue
        else { return nil }
        let choices = options.compactMap { option -> LocalAgentPermission.Option? in
            guard let id = option["optionId"]?.stringValue, let name = option["name"]?.stringValue,
                let kind = option["kind"]?.stringValue.flatMap(LocalAgentPermission.Option.Kind.init(rawValue:))
            else { return nil }
            return LocalAgentPermission.Option(id: id, name: name, kind: kind)
        }
        return LocalAgentPermission(
            id: id, session: LocalAgentSessionID(session), toolCall: call, options: choices)
    }

    static func outcome(_ option: String?) -> JSONValue {
        guard let option else { return ["outcome": ["outcome": "cancelled"]] }
        return ["outcome": ["outcome": "selected", "optionId": .string(option)]]
    }

    private static func toolContent(_ value: JSONValue) -> LocalAgentToolCall.Content? {
        switch value["type"]?.stringValue {
        case "content":
            guard let block = value["content"] else { return nil }
            if let text = text(block) { return .text(text) }
            if block["type"]?.stringValue == "resource_link", let uri = block["uri"]?.stringValue {
                return .link(name: block["name"]?.stringValue ?? uri, uri: uri)
            }
            return block["type"]?.stringValue.map(LocalAgentToolCall.Content.other)
        case "diff":
            guard let path = value["path"]?.stringValue, let new = value["newText"]?.stringValue else { return nil }
            return .diff(LocalAgentDiff(path: path, oldText: value["oldText"]?.stringValue, newText: new))
        case "terminal":
            return value["terminalId"]?.stringValue.map { .terminal(id: $0) }
        default:
            return value["type"]?.stringValue.map(LocalAgentToolCall.Content.other)
        }
    }

    private static func text(_ block: JSONValue?) -> String? {
        guard let block, block["type"]?.stringValue == "text" else { return nil }
        return block["text"]?.stringValue
    }

    private static func planEntry(_ value: JSONValue) -> LocalAgentPlanEntry? {
        guard let content = value["content"]?.stringValue else { return nil }
        return LocalAgentPlanEntry(
            content: content,
            priority: value["priority"]?.stringValue.flatMap(LocalAgentPlanEntry.Priority.init(rawValue:)) ?? .medium,
            status: value["status"]?.stringValue.flatMap(LocalAgentPlanEntry.Status.init(rawValue:)) ?? .pending)
    }

    private static func inputText(_ value: JSONValue) -> String? {
        if value == .null { return nil }
        if let text = value.stringValue { return String(text.prefix(maximumInputBytes)) }
        guard let data = StdioTransport.encoded(value), let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return GuestText.cut(text, maximumBytes: maximumInputBytes).text
    }
}
