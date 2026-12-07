import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// ADR-0150 points 4 and 5.
struct StreamableHTTPExchangeTests {
    static let modern: [String: String] = [
        "Host": "127.0.0.1:7330", "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2026-07-28",
    ]

    static func head(_ fields: [String: String], method: String = "POST", path: String = "/mcp") -> HTTPHead {
        HTTPHead(
            method: method, target: path, fields: fields.sorted { $0.key < $1.key }.map { HTTPField($0.key, $0.value) })
    }

    static func body(_ id: Int?, _ method: String, version: String? = "2026-07-28", _ params: [String: JSONValue] = [:])
        -> Data
    {
        var params = params
        if let version {
            params["_meta"] = ["io.modelcontextprotocol/protocolVersion": .string(version)]
        }
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method), "params": .object(params)]
        if let id {
            message["id"] = .number(Double(id))
        }
        return (try? JSONEncoder().encode(JSONValue.object(message))) ?? Data()
    }

    static func post(_ fields: [String: String], _ body: Data) -> Result<StreamableHTTPExchange.Post, HTTPAnswer> {
        StreamableHTTPExchange.post(head(fields), body: body)
    }

    static func code(_ answer: HTTPAnswer) -> Int? {
        (try? JSONDecoder().decode(JSONValue.self, from: answer.body))?["error"]?["code"]?.intValue
    }

    @Test func headersMustMatchTheBodyElseMinus32020() throws {
        var fields = Self.modern
        fields["Mcp-Method"] = "tools/list"
        let listed = try Self.post(fields, Self.body(1, "tools/list")).get()
        #expect(listed.era == .modern && listed.kind == .request(id: 1, method: "tools/list"))

        for (change, body) in [
            (["Mcp-Method": "tools/call"], Self.body(2, "tools/list")),
            ([:], Self.body(3, "tools/list")),
            (
                ["Mcp-Method": "tools/list", "MCP-Protocol-Version": "2026-07-28"],
                Self.body(4, "tools/list", version: nil)
            ),
            (["Mcp-Method": "tools/list", "Mcp-Name": "x"], Self.body(5, "tools/list")),
            (["Mcp-Method": "tools/call"], Self.body(6, "tools/call", ["name": "vm_list"])),
            (["Mcp-Method": "tools/call", "Mcp-Name": "vm_info"], Self.body(7, "tools/call", ["name": "vm_list"])),
        ] {
            var fields = Self.modern
            fields.merge(change) { $1 }
            let answer = try #require(Self.post(fields, body).failure, "\(change)")
            #expect(answer.status == 400 && Self.code(answer) == StreamableHTTPExchange.headerMismatch, "\(change)")
        }
        var call = Self.modern
        call["Mcp-Method"] = "tools/call"
        call["Mcp-Name"] = "vm_list"
        #expect((try? Self.post(call, Self.body(8, "tools/call", ["name": "vm_list"])).get()) != nil)
    }

    // The tasks extension's requests carry their taskId as Mcp-Name, which must match it.
    @Test func taskRequestsNameTheirTask() throws {
        let task: [String: JSONValue] = ["taskId": "job-1a2b3c4d5e6f", "inputResponses": [:]]
        for method in ["tasks/get", "tasks/update", "tasks/cancel"] {
            var fields = Self.modern
            fields["Mcp-Method"] = method
            fields["Mcp-Name"] = "job-1a2b3c4d5e6f"
            #expect(try Self.post(fields, Self.body(1, method, task)).get().kind == .request(id: 1, method: method))
            fields["Mcp-Name"] = "=?base64?" + Data("job-1a2b3c4d5e6f".utf8).base64EncodedString() + "?="
            #expect((try? Self.post(fields, Self.body(2, method, task)).get()) != nil, "\(method) in base64")

            for name in ["job-000000000000", nil] {
                fields["Mcp-Name"] = name
                let answer = try #require(
                    Self.post(fields, Self.body(3, method, task)).failure, "\(method) \(name ?? "")")
                #expect(answer.status == 400 && Self.code(answer) == StreamableHTTPExchange.headerMismatch, "\(method)")
            }
        }
        // 2025-11-25's tasks have no routing headers.
        var legacy = Self.modern
        legacy["MCP-Protocol-Version"] = "2025-11-25"
        legacy["Mcp-Session-Id"] = "abc"
        let posted = try Self.post(legacy, Self.body(4, "tasks/get", version: nil, task)).get()
        #expect(posted.era == .legacy && posted.kind == .request(id: 4, method: "tasks/get"))
    }

    @Test func mcpNameBase64Sentinel() throws {
        #expect(StreamableHTTPExchange.decodedName("vm_list") == "vm_list")
        let encoded = "=?base64?" + Data("Mạy ảnh".utf8).base64EncodedString() + "?="
        #expect(StreamableHTTPExchange.decodedName(encoded) == "Mạy ảnh")
        #expect(StreamableHTTPExchange.decodedName("=?base64?not base64?=") == nil)
        #expect(StreamableHTTPExchange.decodedName("tab\u{7F}") == nil)

        var fields = Self.modern
        fields["Mcp-Method"] = "resources/read"
        fields["Mcp-Name"] = encoded
        let read = Self.body(1, "resources/read", ["uri": "Mạy ảnh"])
        #expect((try? Self.post(fields, read).get()) != nil)
    }

    @Test func unsupportedVersionAndUnknownMethod() throws {
        var fields = Self.modern
        fields["MCP-Protocol-Version"] = "2099-01-01"
        let answer = try #require(Self.post(fields, Self.body(1, "tools/list", version: "2099-01-01")).failure)
        #expect(answer.status == 400)
        let error = try JSONDecoder().decode(JSONValue.self, from: answer.body)["error"]
        #expect(error?["code"]?.intValue == -32022)
        #expect(error?["data"]?["supported"]?.arrayValue?.contains("2025-03-26") == true)
        #expect(error?["data"]?["supported"]?.arrayValue?.contains("2024-11-05") == false, "HTTP+SSE is not served")

        let missing: JSONValue = ["jsonrpc": "2.0", "id": 1, "error": ["code": -32601, "message": "no"]]
        #expect(StreamableHTTPExchange.status(of: missing, era: .modern) == 404)
        #expect(StreamableHTTPExchange.status(of: missing, era: .legacy) == 200)
        #expect(StreamableHTTPExchange.status(of: ["jsonrpc": "2.0", "id": 1, "result": [:]], era: .modern) == 200)
    }

    @Test func notificationGets202() throws {
        var fields = Self.modern
        fields["Mcp-Method"] = "notifications/cancelled"
        let posted = try Self.post(fields, Self.body(nil, "notifications/cancelled")).get()
        #expect(posted.kind == .notification(method: "notifications/cancelled"))
        #expect(HTTPAnswer.accepted.status == 202 && HTTPAnswer.accepted.body.isEmpty)
    }

    @Test func modernRefusesGetAndDeleteWith405() throws {
        for method in ["GET", "DELETE"] {
            var fields = Self.modern
            fields["Accept"] = "text/event-stream"
            let answer = try #require(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: method)).failure)
            #expect(answer.status == 405, "\(method)")
        }
        let screened = StreamableHTTPExchange.screen(Self.head(Self.modern, method: "PUT"), rules: .local)
        #expect(screened?.status == 405)
    }

    @Test func missingVersionHeaderIs20250326() throws {
        var fields = Self.modern
        fields["MCP-Protocol-Version"] = nil
        let initialize = Self.body(1, "initialize", version: nil, ["protocolVersion": "2025-03-26"])
        let posted = try Self.post(fields, initialize).get()
        #expect(posted.era == .legacy && posted.version == "2025-03-26")

        let modernBody = Self.body(2, "tools/list")
        let refused = try #require(Self.post(fields, modernBody).failure)
        #expect(refused.status == 400 && Self.code(refused) == StreamableHTTPExchange.headerMismatch)

        fields["MCP-Protocol-Version"] = "2025-06-18"
        fields["Mcp-Session-Id"] = "abc"
        let legacy = try Self.post(fields, Self.body(3, "tools/list", version: nil)).get()
        #expect(legacy.era == .legacy && legacy.version == "2025-06-18" && legacy.session == "abc")
    }

    @Test func legacySessionIdsAreUnguessableAndOneARequest() throws {
        let first = StreamableHTTPExchange.newSessionID()
        let second = StreamableHTTPExchange.newSessionID()
        #expect(first != second && first.count == 32 && RemoteSessionID(first) != nil)

        var fields = Self.modern
        fields["MCP-Protocol-Version"] = "2025-06-18"
        fields["Mcp-Session-Id"] = first
        #expect(try StreamableHTTPExchange.sessionRequest(Self.head(fields, method: "DELETE")).get() == first)
        fields["Accept"] = "application/json"
        #expect(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: "GET")).failure?.status == 406)
        fields["Accept"] = "text/event-stream;q=0.000"
        #expect(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: "GET")).failure?.status == 406)
        // A signed quality is no quality, as for every number a client sends (ADR-0103 point 9).
        fields["Accept"] = "text/event-stream;q=-0"
        #expect(try StreamableHTTPExchange.sessionRequest(Self.head(fields, method: "GET")).get() == first)
        #expect(StreamableHTTPExchange.unknownSession.status == 404)

        let twice = [HTTPField("Mcp-Session-Id", first), HTTPField("Mcp-Session-Id", second)]
        let doubled = HTTPHead(method: "DELETE", target: "/mcp", fields: twice)
        #expect(StreamableHTTPExchange.sessionRequest(doubled).failure?.status == 405)
    }

    // A GET or DELETE names a version this endpoint serves, or none, before a stream opens or a session ends.
    @Test func getAndDeleteCheckTheirVersion() throws {
        let session = StreamableHTTPExchange.newSessionID()
        for method in ["GET", "DELETE"] {
            var fields = ["Host": "127.0.0.1:7330", "Accept": "text/event-stream", "Mcp-Session-Id": session]
            #expect(try StreamableHTTPExchange.sessionRequest(Self.head(fields, method: method)).get() == session)

            fields["MCP-Protocol-Version"] = "2099-01-01"
            let unknown = try #require(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: method)).failure)
            #expect(unknown.status == 400 && Self.code(unknown) == -32022, "\(method)")

            fields["MCP-Protocol-Version"] = "2024-11-05"
            #expect(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: method)).failure?.status == 400)

            fields["MCP-Protocol-Version"] = "2026-07-28"
            #expect(StreamableHTTPExchange.sessionRequest(Self.head(fields, method: method)).failure?.status == 405)

            fields["MCP-Protocol-Version"] = nil
            let twice =
                Self.head(fields, method: method).fields + [
                    HTTPField("MCP-Protocol-Version", "2025-06-18"), HTTPField("MCP-Protocol-Version", "2025-11-25"),
                ]
            let doubled = HTTPHead(method: method, target: "/mcp", fields: twice)
            #expect(StreamableHTTPExchange.sessionRequest(doubled).failure?.status == 400)
        }
    }

    @Test func originAndHostRulesPerListener() {
        var fields = Self.modern
        #expect(StreamableHTTPExchange.screen(Self.head(fields), rules: .local) == nil)
        fields["Host"] = "localhost:7330"
        fields["Origin"] = "http://localhost:7330"
        #expect(StreamableHTTPExchange.screen(Self.head(fields), rules: .local) == nil)
        fields["Host"] = "[::1]:7330"
        fields["Origin"] = "http://[::1]:7330"
        #expect(StreamableHTTPExchange.screen(Self.head(fields), rules: .local) == nil)

        for host in [
            "evil.example:7330", "127.0.0.1", "127.0.0.1:80", "[::1]", "[::1]:80", "::1:7330", "[0:0:0:0:0:0:0:1]:7330",
            "192.168.1.2:7330",
        ] {
            var rebound = Self.modern
            rebound["Host"] = host
            #expect(StreamableHTTPExchange.screen(Self.head(rebound), rules: .local)?.status == 421, "\(host)")
        }
        let noHost = HTTPHead(method: "POST", target: "/mcp", fields: [])
        #expect(StreamableHTTPExchange.screen(noHost, rules: .local)?.status == 421)

        for origin in ["https://evil.example", "http://127.0.0.1:8080", "null", "http://localhost", "http://[::1]"] {
            var cross = Self.modern
            cross["Origin"] = origin
            #expect(StreamableHTTPExchange.screen(Self.head(cross), rules: .local)?.status == 403, "\(origin)")
        }
        #expect(StreamableHTTPExchange.screen(Self.head(Self.modern, path: "/"), rules: .local)?.status == 404)
    }

    @Test func bearerTakesOnlyATokensForm() {
        let secret = RemoteTokenSecret.make().text
        var fields = Self.modern
        fields["Authorization"] = "Bearer \(secret)"
        #expect(StreamableHTTPExchange.bearer(Self.head(fields))?.text == secret)
        for value in ["Basic \(secret)", "Bearer", "Bearer osm_short", "bearer  \(secret)x"] {
            fields["Authorization"] = value
            #expect(StreamableHTTPExchange.bearer(Self.head(fields)) == nil, "\(value)")
        }
        #expect(StreamableHTTPExchange.unauthorized.status == 401)
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
