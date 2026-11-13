import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting

@testable import OSMatesACP

// An agent's standard output as the app reads it: each line through the client's wire, the events it yields read as the
// panel reads them, diffs to their lines. Every answer the client sends is JSON-RPC 2.0 to an id the input's requests
// used, and the events end with the agent's exit (ADR-0103, ADR-0200).
enum ACPMessagesFuzz {
    final class Agent: LocalAgentProcess {
        let lines = FakeLineChannel()
        var channel: any LineChannel { lines }
        func exited() async -> LocalAgentExit { LocalAgentExit(status: 0) }
        func terminate() {}
    }

    static let target = FuzzTarget(
        name: "acp-messages", maximumSize: 8192,
        tokens: [
            #""jsonrpc":"2.0""#, #""id":"#, #""method":"#, #""params":"#, #""result":"#, #""error":"#,
            "session/update", "session/request_permission", "$/cancel_request", "fs/read_text_file",
            "terminal/create", #""sessionUpdate":"#, "agent_message_chunk", "agent_thought_chunk",
            "user_message_chunk", "tool_call", "tool_call_update", "plan", "session_info_update", #""toolCallId":"#,
            #""content":"#, #""type":"diff""#, #""oldText":"#, #""newText":"#, #""path":"#, #""locations":"#,
            #""rawInput":"#, #""options":"#, #""optionId":"#, #""kind":"#, "allow_once", "reject_once",
            #""requestId":"#,
            #""entries":"#, #""status":"#, #""sessionId":"sess-1""#, "\n", "\\n", "\u{202E}",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let input = Array(bytes)
        let done = DispatchSemaphore(value: 0)
        Task {
            await run(input)
            done.signal()
        }
        done.wait()
    }

    static func run(_ bytes: [UInt8]) async {
        let process = Agent()
        var requests = Set<JSONValue>()
        for line in bytes.split(separator: UInt8(ascii: "\n")) {
            let data = Data(line)
            process.lines.deliver(data)
            if let message = try? JSONRPCMessage(parsing: data), message.method != nil, let id = message.id {
                requests.insert(id)
            }
        }
        process.lines.end()
        let wire = ACPConnection.Wire(process: process)
        await wire.start()
        var exited = false
        for await event in wire.events {
            switch event {
            case .update(_, .toolCall(let call)): read(call.content)
            case .update(_, .toolCallUpdate(let update)): read(update.content ?? [])
            case .permission(let permission):
                read(permission.toolCall.content ?? [])
                await wire.answer(permission.id, with: permission.options.first?.id)
            case .exited: exited = true
            default: break
            }
        }
        guard exited else { fatalError("acp-messages: the events ended without the agent's exit") }
        for line in process.lines.sent {
            guard let message = try? JSONRPCMessage(parsing: line), message.isResponse, let id = message.id,
                requests.contains(id)
            else { fatalError("acp-messages: an answer that is not JSON-RPC 2.0 to a request the agent made") }
        }
    }

    private static func read(_ content: [LocalAgentToolCall.Content]) {
        for case .diff(let diff) in content {
            let lines = diff.lines
            guard lines.count <= 2 * LocalAgentDiff.maximumLines else {
                fatalError("acp-messages: a diff past its bound")
            }
        }
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed(
            "turn",
            Array(
                [
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"Hello"}}}}"#,
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"plan","entries":[{"content":"Look","priority":"high","status":"in_progress"}]}}}"#,
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"tool_call","toolCallId":"c1","title":"Edit","kind":"edit","status":"pending","rawInput":{"path":"/w/a"}}}}"#,
                    #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed","content":[{"type":"diff","path":"/w/a","oldText":"a\nb\n","newText":"a\nc\n"}],"locations":[{"path":"/w/a","line":2}]}}}"#,
                ].joined(separator: "\n").utf8)),
        FuzzSeed(
            "permission",
            Array(
                [
                    #"{"jsonrpc":"2.0","id":"q1","method":"session/request_permission","params":{"sessionId":"sess-1","toolCall":{"toolCallId":"c1","title":"Run ls","kind":"execute"},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}"#,
                    #"{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"q1"}}"#,
                    #"{"jsonrpc":"2.0","id":7,"method":"fs/read_text_file","params":{"sessionId":"sess-1","path":"/etc/hosts"}}"#,
                ].joined(separator: "\n").utf8)),
        FuzzSeed(
            "replies",
            Array(
                [
                    #"{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#,
                    #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Authentication required"}}"#,
                    #"not json"#,
                ].joined(separator: "\n").utf8)),
    ]
}
