import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesMCP

// A request as NIOHTTP1 hands it over; every refusal is a transport status with a JSON-RPC error or nothing (ADR-0103).
enum MCPHTTPFuzz {
    static let screenStatuses: Set<Int> = [403, 404, 405, 421]
    static let postStatuses: Set<Int> = [400, 406, 415]

    // `METHOD TARGET`, then `Name: value` lines up to an empty line, then the body.
    static func request(_ bytes: [UInt8]) -> (HTTPHead, Data) {
        let text = String(decoding: bytes, as: UTF8.self)
        let parts = text.components(separatedBy: "\n\n")
        var lines = (parts.first ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let start = lines.isEmpty ? [] : lines.removeFirst().split(separator: " ", maxSplits: 1).map(String.init)
        let fields = lines.compactMap { line -> HTTPField? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return HTTPField(
                String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        let head = HTTPHead(method: start.first ?? "", target: start.dropFirst().first ?? "", fields: fields)
        return (head, Data(parts.dropFirst().joined(separator: "\n\n").utf8))
    }

    static let target = FuzzTarget(
        name: "mcp-http", maximumSize: 4096,
        tokens: [
            "POST /mcp", "GET /mcp", "DELETE /mcp", "Host: 127.0.0.1:7330", "Host: localhost:7330",
            "Origin: http://127.0.0.1:7330", "Authorization: Bearer osm_", "Content-Type: application/json",
            "Accept: application/json, text/event-stream", "MCP-Protocol-Version: 2026-07-28",
            "MCP-Protocol-Version: 2025-06-18", "Mcp-Method: ", "Mcp-Name: =?base64?", "?=", "Mcp-Session-Id: ",
            #""jsonrpc":"2.0""#, #""id":"#, #""method":"#, #""params":"#, #""_meta":"#,
            #""io.modelcontextprotocol/protocolVersion":"#, "tools/call", "tools/list", "initialize", "tasks/get",
            #""taskId":"#, "\n\n",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let (head, body) = request(Array(bytes))
        _ = StreamableHTTPExchange.bearer(head)
        for value in head.values(StreamableHTTPExchange.nameField) {
            if let name = StreamableHTTPExchange.decodedName(value),
                value.utf8.contains(where: { $0 < 0x20 && $0 != 0x09 })
            {
                fatalError("mcp-http: a name \(name.debugDescription) from a field with control characters")
            }
        }
        if let refusal = StreamableHTTPExchange.screen(head, rules: .local) {
            guard screenStatuses.contains(refusal.status) else {
                fatalError("mcp-http: the screen answered \(refusal.status)")
            }
            check(refusal)
            return
        }
        switch head.method {
        case "POST":
            switch StreamableHTTPExchange.post(head, body: body) {
            case .failure(let refusal):
                guard postStatuses.contains(refusal.status) else {
                    fatalError("mcp-http: a POST got \(refusal.status)")
                }
                check(refusal)
            case .success(let post):
                check(post, head)
            }
        default:
            switch StreamableHTTPExchange.sessionRequest(head) {
            case .failure(let refusal):
                guard [400, 405, 406].contains(refusal.status) else {
                    fatalError("mcp-http: a \(head.method) got \(refusal.status)")
                }
                check(refusal)
            case .success:
                let versions = head.values(StreamableHTTPExchange.versionField)
                guard versions.allSatisfy(StreamableHTTPExchange.httpLegacyVersions.contains), versions.count <= 1
                else {
                    fatalError("mcp-http: a \(head.method) of a version this endpoint does not serve")
                }
            }
        }
    }

    // A refusal's body is nothing or a JSON-RPC 2.0 error.
    static func check(_ refusal: HTTPAnswer) {
        guard !refusal.body.isEmpty else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: refusal.body),
            message["jsonrpc"] == "2.0", message["error"]?["code"]?.intValue != nil
        else { fatalError("mcp-http: a refusal's body is no JSON-RPC error") }
    }

    static func check(_ post: StreamableHTTPExchange.Post, _ head: HTTPHead) {
        switch post.era {
        case .modern:
            let versions = head.values(StreamableHTTPExchange.versionField)
            guard MCPServer.modernVersions.contains(post.version), versions == [post.version],
                post.message["params"]?["_meta"]?[MCPServer.protocolVersionKey]?.stringValue == post.version
            else { fatalError("mcp-http: a 2026-07-28 POST whose version does not match") }
            if let method = post.message["method"]?.stringValue,
                head.values(StreamableHTTPExchange.methodField) != [method]
            {
                fatalError("mcp-http: a 2026-07-28 POST whose Mcp-Method does not match")
            }
            guard post.session == nil, post.kind != .response else {
                fatalError("mcp-http: a 2026-07-28 POST with a session or a response")
            }
        case .stdio:
            fatalError("mcp-http: HTTP read as a paired Mac's lines")
        case .legacy:
            guard StreamableHTTPExchange.httpLegacyVersions.contains(post.version) else {
                fatalError("mcp-http: an older POST of version \(post.version)")
            }
        }
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed(
            "modern-list",
            Array(
                """
                POST /mcp
                Host: 127.0.0.1:7330
                Content-Type: application/json
                Accept: application/json, text/event-stream
                Authorization: Bearer osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaq
                MCP-Protocol-Version: 2026-07-28
                Mcp-Method: tools/list

                {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
                """.utf8)),
        FuzzSeed(
            "modern-call-base64-name",
            Array(
                """
                POST /mcp
                Host: localhost:7330
                Content-Type: application/json
                MCP-Protocol-Version: 2026-07-28
                Mcp-Method: tools/call
                Mcp-Name: =?base64?dm1fbGlzdA==?=

                {"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"vm_list","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
                """.utf8)),
        FuzzSeed(
            "modern-task-get",
            Array(
                """
                POST /mcp
                Host: 127.0.0.1:7330
                Content-Type: application/json
                MCP-Protocol-Version: 2026-07-28
                Mcp-Method: tasks/get
                Mcp-Name: job-1a2b3c4d5e6f

                {"jsonrpc":"2.0","id":2,"method":"tasks/get","params":{"taskId":"job-1a2b3c4d5e6f","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
                """.utf8)),
        FuzzSeed(
            "legacy-initialize",
            Array(
                """
                POST /mcp
                Host: 127.0.0.1:7330
                Content-Type: application/json
                Accept: application/json, text/event-stream

                {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{}}}
                """.utf8)),
        FuzzSeed(
            "legacy-session-get",
            Array(
                """
                GET /mcp
                Host: 127.0.0.1:7330
                Accept: text/event-stream
                Mcp-Session-Id: 0123456789abcdef0123456789abcdef
                MCP-Protocol-Version: 2025-06-18

                """.utf8)),
        FuzzSeed(
            "rebound-host",
            Array(
                """
                POST /mcp
                Host: attacker.example:7330
                Origin: https://attacker.example

                {}
                """.utf8)),
    ]
}
