import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesTesting

@testable import OSMatesRemote

// A tailnet peer's request as NIOHTTP1 hands it over; the first byte's low bit adds a session (ADR-0103, ADR-0174).
enum TailnetHTTPFuzz {
    static let site = fixed(TailnetName("studio.tail1234.ts.net"))
    static let host = TailnetListener.host(site)
    static let origin = TailnetListener.origin(site)
    static let passkey = fixed(RemoteDeviceID("key-0123456789ab"))
    static let question = fixed(ApprovalID("apr-0123456789ab"))
    static let signer = FakePushSigner()
    static let key = P256.Signing.PrivateKey().publicKey.derRepresentation
    static let screenStatuses: Set<Int> = [403, 405, 413, 415, 421]
    static let statuses: Set<Int> = [200, 400, 401, 403, 404, 409, 426, 429, 503]

    static func fixed<Value>(_ value: Value?) -> Value {
        guard let value else { fatalError("tailnet-http: a fixed value doesn't parse") }
        return value
    }

    // `METHOD TARGET`, then `Name: value` lines up to an empty line, then the body.
    static func request(_ bytes: ArraySlice<UInt8>) -> (HTTPHead, Data) {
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
        name: "tailnet-http", maximumSize: 4096,
        tokens: [
            "GET /", "POST /", "/v1/web/me", "/v1/web/machines", "/v1/web/questions", "/v1/web/questions/",
            "apr-0123456789ab", "/v1/web/passkeys/options", "/v1/web/passkeys", "/v1/web/session/options",
            "/v1/web/session", "/v1/web/session/end", "/v1/web/push", "/v1/web/push/remove", "/passkeys/new",
            "/approve/", "Host: studio.tail1234.ts.net:7332", "Origin: https://studio.tail1234.ts.net:7332",
            "Content-Type: application/json", "Content-Length: ", "Cookie: __Host-osm=", "; ", #""code":"#,
            #""ticket":"#, #""credential":"#, #""clientData":"#, #""authenticatorData":"#, #""publicKey":"#,
            #""signature":"#, #""name":"#, #""allow":true"#, #""duration":"#, #""endpoint":"#,
            "https://web.push.apple.com/", #""keys":{"p256dh":"#, #""auth":"#, "\n\n", "/v1/web/view", "?machine=",
            "&machine=", "Upgrade: websocket", "%20", "/v1/web/control", "/v1/web/sign-in", "/v1/web/session-undo",
            "/v1/web/undo", "/v1/web/power", #""machine":"dev""#, #""change":"pause""#, #""change":"end""#,
            #""action":"shutDown""#, #""action":"start""#, #""snapshot":"0B5C6A2E-4D1F-4C83-9D2B-7A1E5F3C9B10""#,
            #""assumingLocked":true"#,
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

    // What the request reached, for the seeds' own test.
    struct Reached {
        var helper: FakePasskeyHelper
        // The passkey of a view's upgrade the endpoint took.
        var admitted: RemoteDeviceID?
    }

    @discardableResult static func run(_ input: [UInt8]) async -> Reached? {
        guard let first = input.first else { return nil }
        var (head, body) = request(input.dropFirst())
        let helper = FakePasskeyHelper(
            machines: [RemoteMachine(id: VirtualMachineID(), name: "dev", state: .running, system: .linux)],
            questions: [
                ApprovalRequest(
                    id: question, sequence: 1, client: AgentClient(key: "team:T:agent", kind: .team, name: "agent"),
                    session: .remote(RemoteSessionID()),
                    subject: .grant(
                        GrantQuestion(
                            target: .machine(VirtualMachineID()), machineName: "dev", needed: [.observe, .input],
                            offered: [.guestFiles])),
                    createdAt: .now)
            ])
        let sessions = WebSessions()
        await sessions.follow([
            TailnetPasskey(
                Passkey(
                    id: passkey, name: "iPhone", site: site, credential: Data(repeating: 7, count: 16), publicKey: key,
                    addedAt: .now))
        ])
        let cookie = await sessions.open(passkey)
        if first & 1 == 1 {
            head.fields.append(HTTPField("Cookie", "\(TailnetListener.cookie)=\(cookie)"))
        }
        let views = FakeRemoteViewOpener()
        let endpoint = WebEndpoint(
            site: site, macName: "Studio", requests: helper, service: helper, sessions: sessions, signer: signer,
            views: views, viewChannel: { ViewSocket($0) })

        let admitted = await endpoint.admitView(head)
        if let admitted {
            guard head.method == "GET", head.path == WebEndpoint.viewPath, head.values("Host").count == 1,
                head.value("Host")?.lowercased() == host, head.values("Origin") == [origin]
            else { fatalError("tailnet-http: a view's upgrade for another name or origin was taken") }
            guard WebEndpoint.cookie(in: head) == cookie, admitted.passkey == passkey else {
                fatalError("tailnet-http: a view's upgrade was taken without its session")
            }
            guard (1...DeviceProtocol.maximumMachineName).contains(admitted.machine.utf8.count) else {
                fatalError("tailnet-http: a view's upgrade named no machine")
            }
        }
        let reached = Reached(helper: helper, admitted: admitted?.passkey)

        if let refusal = endpoint.screen(head) {
            guard admitted == nil else { fatalError("tailnet-http: an upgrade the screen refuses was taken") }
            guard screenStatuses.contains(refusal.status) else {
                fatalError("tailnet-http: the screen answered \(refusal.status)")
            }
            check(refusal)
            return reached
        }
        guard head.values("Host").count == 1, head.value("Host")?.lowercased() == host else {
            fatalError("tailnet-http: a request for another name passed the screen")
        }
        if head.method == "POST" {
            guard head.values("Origin") == [origin],
                head.value("Content-Type")?.lowercased().hasPrefix("application/json") == true
            else { fatalError("tailnet-http: a POST without this origin or JSON passed the screen") }
        }

        let answer = await endpoint.answer(head, body: body)
        guard statuses.contains(answer.status) else { fatalError("tailnet-http: an answer of \(answer.status)") }
        check(answer)
        guard views.opened.isEmpty else { fatalError("tailnet-http: a request opened a view before its socket was up") }
        if admitted != nil, answer.status != 426 {
            fatalError("tailnet-http: a view's upgrade was taken that its request answers with \(answer.status)")
        }
        guard helper.registrations.isEmpty, helper.signIns.isEmpty else {
            fatalError("tailnet-http: a passkey was added or signed in without its authenticator's signature")
        }
        if helper.machineRequests > 0 {
            guard head.method == "POST", WebEndpoint.controlPaths.contains(head.path) else {
                fatalError("tailnet-http: a machine's control reached osmatesd from \(head.method) \(head.path)")
            }
            let machines =
                helper.machineSignIns.map(\.0) + helper.controls.map(\.1) + helper.undoReads.map(\.0)
                + helper.undos.map(\.0) + helper.powers.map(\.1)
            guard machines.allSatisfy({ (1...DeviceProtocol.maximumMachineName).contains($0.utf8.count) }) else {
                fatalError("tailnet-http: a machine's control named a machine past the device protocol's bounds")
            }
        }
        let cookies = answer.fields.filter { $0.name == "Set-Cookie" }.map(\.value)
        guard WebEndpoint.cookie(in: head) == cookie else {
            guard helper.reads.isEmpty, helper.subscriptions.isEmpty, helper.removed.isEmpty, helper.answers.isEmpty,
                helper.machineRequests == 0
            else { fatalError("tailnet-http: a request without a session reached osmatesd") }
            guard cookies.isEmpty else { fatalError("tailnet-http: a request without a session got a cookie") }
            return reached
        }
        let devices =
            helper.reads + helper.subscriptions.map(\.0) + helper.removed.map(\.0) + helper.answers.map(\.2)
            + helper.machineSignIns.map(\.2) + helper.controls.map(\.2) + helper.undoReads.map(\.1)
            + helper.undos.map(\.2) + helper.powers.map(\.2)
        guard devices.allSatisfy({ $0 == passkey }) else {
            fatalError("tailnet-http: a session's request reached osmatesd as another device")
        }
        guard helper.answers.allSatisfy({ $0.0 == question }) else {
            fatalError("tailnet-http: an answer to a question nobody asked")
        }
        guard cookies.allSatisfy({ $0.hasPrefix("\(TailnetListener.cookie)=;") }) else {
            fatalError("tailnet-http: a signed-in request got a new session")
        }
        return reached
    }

    // Nothing is cached, every answer carries the page's policy, and an API's body is JSON.
    static func check(_ answer: HTTPAnswer) {
        guard answer.fields.contains(HTTPField("Cache-Control", "no-store")),
            answer.fields.contains(where: {
                $0.name == "Content-Security-Policy" && $0.value.hasPrefix("default-src 'none'")
            })
        else { fatalError("tailnet-http: an answer without its policy") }
        let type = answer.fields.first { $0.name == "Content-Type" }?.value ?? ""
        if type.hasPrefix("application/json"), (try? JSONSerialization.jsonObject(with: answer.body)) == nil {
            fatalError("tailnet-http: a JSON answer that isn't JSON")
        }
    }

    static func seed(_ label: String, session: Bool, _ text: String) -> FuzzSeed {
        FuzzSeed(label, [session ? 1 : 0] + Array(text.utf8))
    }

    static let base64 = "AAECAwQFBgcICQoLDA0ODw"
    // RFC 8291's example user agent key.
    static let userAgentKey = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"

    static let seeds: [FuzzSeed] = [
        seed(
            "page", session: false,
            """
            GET /approve/apr-0123456789ab
            Host: studio.tail1234.ts.net:7332

            """),
        seed(
            "me", session: false,
            """
            GET /v1/web/me
            Host: Studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332

            """),
        seed(
            "machines-forged-cookie", session: false,
            """
            GET /v1/web/machines
            Host: studio.tail1234.ts.net:7332
            Cookie: theme=dark; __Host-osm=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA

            """),
        seed(
            "passkey-options", session: false,
            """
            POST /v1/web/passkeys/options
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"code":"AAAAAAAAAAAAAAAAAAAAAA"}
            """),
        seed(
            "registration", session: false,
            """
            POST /v1/web/passkeys
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"ticket":"\(base64)","code":"AAAAAAAAAAAAAAAAAAAAAA","name":"iPhone","credential":"\(base64)",\
            "clientData":"\(base64)","authenticatorData":"\(base64)","publicKey":"\(base64)"}
            """),
        seed(
            "sign-in", session: false,
            """
            POST /v1/web/session
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json; charset=utf-8

            {"ticket":"\(base64)","credential":"BwcHBwcHBwcHBwcHBwcHBw","clientData":"\(base64)",\
            "authenticatorData":"\(base64)","signature":"\(base64)"}
            """),
        seed(
            "rebound-host", session: true,
            """
            POST /v1/web/questions/apr-0123456789ab
            Host: attacker.example:7332
            Origin: https://attacker.example:7332
            Content-Type: application/json

            {"allow":true}
            """),
        seed(
            "questions", session: true,
            """
            GET /v1/web/questions
            Host: studio.tail1234.ts.net:7332

            """),
        seed(
            "answer", session: true,
            """
            POST /v1/web/questions/apr-0123456789ab
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"allow":true,"duration":"24h"}
            """),
        seed(
            "subscribe", session: true,
            """
            POST /v1/web/push
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"endpoint":"https://web.push.apple.com/QGuQ",\
            "keys":{"p256dh":"\(userAgentKey)","auth":"BTBZMqHH6r4Tts7J_aSIgg"}}
            """),
        seed(
            "view", session: true,
            """
            GET /v1/web/view?machine=0B5C6A2E-4D1F-4C83-9D2B-7A1E5F3C9B10
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Upgrade: websocket

            """),
        seed(
            "view-cross-site", session: true,
            """
            GET /v1/web/view?machine=dev
            Host: studio.tail1234.ts.net:7332
            Origin: https://attacker.example
            Upgrade: websocket

            """),
        seed(
            "view-no-session", session: false,
            """
            GET /v1/web/view?machine=dev&machine=other
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332

            """),
        seed(
            "control", session: true,
            """
            POST /v1/web/control
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev","change":"pause"}
            """),
        seed(
            "control-no-session", session: false,
            """
            POST /v1/web/control
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev","change":"end"}
            """),
        seed(
            "control-cross-site", session: true,
            """
            POST /v1/web/power
            Host: studio.tail1234.ts.net:7332
            Origin: https://attacker.example
            Content-Type: application/json

            {"machine":"dev","action":"shutDown"}
            """),
        seed(
            "machine-sign-in", session: true,
            """
            POST /v1/web/sign-in
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev","assumingLocked":true}
            """),
        seed(
            "session-undo", session: true,
            """
            POST /v1/web/session-undo
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev"}
            """),
        seed(
            "undo", session: true,
            """
            POST /v1/web/undo
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev","snapshot":"0B5C6A2E-4D1F-4C83-9D2B-7A1E5F3C9B10"}
            """),
        seed(
            "power", session: true,
            """
            POST /v1/web/power
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"dev","action":"start"}
            """),
        seed(
            "power-no-machine", session: true,
            """
            POST /v1/web/power
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {"machine":"","action":"suspend"}
            """),
        seed(
            "sign-out", session: true,
            """
            POST /v1/web/session/end
            Host: studio.tail1234.ts.net:7332
            Origin: https://studio.tail1234.ts.net:7332
            Content-Type: application/json

            {}
            """),
    ]
}
