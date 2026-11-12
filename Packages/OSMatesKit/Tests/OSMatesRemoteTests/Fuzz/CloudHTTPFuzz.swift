import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting

@testable import OSMatesRemote

// Anyone on the internet's request to the Funnel name, as NIOHTTP1 hands it over: nothing but a live access token of
// the grant opens a session, nothing reaches osmatesd's token endpoint but a parsed request, and every answer is one of
// the endpoint's (ADR-0103, ADR-0194). The first byte's low bit sends the grant's access token.
enum CloudHTTPFuzz {
    static let site = TailnetHTTPFuzz.fixed(TailnetName("studio.tail1234.ts.net"))
    static let host = CloudListener.host(site)
    static let screenStatuses: Set<Int> = [401, 403, 404, 405, 411, 413, 415, 421, 400, 406]
    static let statuses: Set<Int> = [200, 201, 202, 400, 401, 404, 405, 406, 415, 429, 503]

    static let target = FuzzTarget(
        name: "cloud-http", maximumSize: 4096,
        tokens: [
            "GET /", "POST /", "/mcp", "/oauth/token", "/oauth/register", "/.well-known/oauth-protected-resource",
            "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server",
            "Host: studio.tail1234.ts.net:8443", "Origin: https://studio.tail1234.ts.net:8443",
            "Content-Type: application/x-www-form-urlencoded", "Content-Type: application/json", "Content-Length: ",
            "Authorization: Bearer osa_", "Authorization: Basic ", "MCP-Protocol-Version: 2026-07-28",
            "Mcp-Method: tools/list", "grant_type=authorization_code", "grant_type=refresh_token", "code_verifier=",
            #""redirect_uris":["#, #""jsonrpc":"2.0""#, "\n\n",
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

    struct Reached {
        var clients: FakeCloudClients
        var opener: FakeRemoteSessionOpener
        var status: Int
    }

    @discardableResult static func run(_ input: [UInt8]) async -> Reached? {
        guard let first = input.first else { return nil }
        var (head, body) = TailnetHTTPFuzz.request(input.dropFirst())
        let clients = FakeCloudClients()
        clients.answerTokens(with: .refused(OAuthError(.invalidGrant, "fuzz")))
        let opener = FakeRemoteSessionOpener()
        if first & 1 == 1 {
            head.fields.removeAll { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
            head.fields.append(HTTPField("Authorization", "Bearer \(opener.cloudSecret.text)"))
        }
        let mcp = MCPEndpoint(
            rules: .cloud(site), opener: opener,
            makeServer: MCPEndpoint.sessionServer(version: "1.0.0", recognizer: FakeTextRecognizer()))
        let endpoint = CloudEndpoint(site: site, macName: "Studio", mcp: mcp, service: clients)

        if let refusal = endpoint.screen(head) {
            guard screenStatuses.contains(refusal.status) else {
                fatalError("cloud-http: the screen answered \(refusal.status)")
            }
            return Reached(clients: clients, opener: opener, status: refusal.status)
        }
        guard head.values("Host").count == 1, head.value("Host")?.lowercased() == host else {
            fatalError("cloud-http: a request for another name passed the screen")
        }
        let reply = await endpoint.respond(to: head, body: body, peer: CloudWebListener.peer)
        await mcp.closeAll()
        let status: Int
        switch reply {
        case .answer(let answer):
            guard statuses.contains(answer.status) else { fatalError("cloud-http: an answer of \(answer.status)") }
            if answer.status == 401, head.path == CloudListener.mcpPath,
                !answer.fields.contains(where: {
                    $0.name == "WWW-Authenticate" && $0.value.contains("resource_metadata")
                })
            {
                fatalError("cloud-http: a refused MCP request without the resource's metadata")
            }
            status = answer.status
        case .stream:
            guard head.path == CloudListener.mcpPath else { fatalError("cloud-http: a stream outside /mcp") }
            status = 200
        }
        let opened = opener.opened.map(\.hello.credential)
        guard opened.allSatisfy({ $0 == .cloud(opener.cloudSecret.digest) }) else {
            fatalError("cloud-http: a session opened without the grant's access token")
        }
        if !opened.isEmpty, head.path != CloudListener.mcpPath {
            fatalError("cloud-http: a session opened outside /mcp")
        }
        if !clients.calls.tokens.isEmpty, head.path != CloudListener.tokenPath || head.method != "POST" {
            fatalError("cloud-http: osmatesd's token endpoint was asked outside a POST to it")
        }
        if !clients.calls.registrations.isEmpty, head.path != CloudListener.registrationPath {
            fatalError("cloud-http: a client was registered outside a POST to the registration endpoint")
        }
        return Reached(clients: clients, opener: opener, status: status)
    }

    static func seed(_ label: String, token: Bool, _ text: String) -> FuzzSeed {
        FuzzSeed(label, [token ? 1 : 0] + Array(text.utf8))
    }

    static let seeds: [FuzzSeed] = [
        seed(
            "server-metadata", token: false,
            """
            GET /.well-known/oauth-authorization-server
            Host: studio.tail1234.ts.net:8443

            """),
        seed(
            "resource-metadata", token: false,
            """
            GET /.well-known/oauth-protected-resource/mcp
            Host: studio.tail1234.ts.net:8443

            """),
        seed(
            "register", token: false,
            """
            POST /oauth/register
            Host: studio.tail1234.ts.net:8443
            Content-Type: application/json
            Content-Length: 62

            {"redirect_uris":["https://claude.ai/cb"],"client_name":"C"}
            """),
        seed(
            "token", token: false,
            """
            POST /oauth/token
            Host: studio.tail1234.ts.net:8443
            Content-Type: application/x-www-form-urlencoded
            Content-Length: 119

            grant_type=authorization_code&code=osc_x&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&client_id=c
            """),
        seed(
            "mcp-no-token", token: false,
            """
            POST /mcp
            Host: studio.tail1234.ts.net:8443
            Content-Type: application/json
            MCP-Protocol-Version: 2026-07-28
            Mcp-Method: tools/list

            {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
            """),
        seed(
            "mcp-token", token: true,
            """
            POST /mcp
            Host: studio.tail1234.ts.net:8443
            Content-Type: application/json
            MCP-Protocol-Version: 2026-07-28
            Mcp-Method: tools/list

            {"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
            """),
    ]
}
