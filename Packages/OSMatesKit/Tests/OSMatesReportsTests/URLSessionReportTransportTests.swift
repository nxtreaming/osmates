import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesReports
import Synchronization
import Testing

// The transport against a URLProtocol that answers for one host per test and keeps each request (ADR-0126 point 10).
final class ReportsStub: URLProtocol {
    struct Answer: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
        // A redirect to this path of the same host, which the URL loading system asks the task's delegate about.
        var location: String?
    }

    struct Seen: Sendable {
        var method: String
        var headers: [String: String]
        var body: Data
    }

    private static let state = Mutex<(answers: [String: [Answer]], seen: [String: [Seen]])>(([:], [:]))

    static func host(answering answers: [Answer]) -> URL {
        let host = "\(UUID().uuidString.lowercased()).test"
        state.withLock { $0.answers[host] = answers }
        return URL(string: "https://\(host)/api/reports/v1") ?? URL(filePath: "/")
    }

    static func seen(_ url: URL) -> [Seen] {
        state.withLock { $0.seen[url.host() ?? ""] ?? [] }
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReportsStub.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasSuffix(".test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer[..<count])
            }
            stream.close()
        }
        let seen = Seen(method: request.httpMethod ?? "", headers: request.allHTTPHeaderFields ?? [:], body: body)
        let answer = Self.state.withLock { state -> Answer in
            state.seen[host, default: []].append(seen)
            let answers = state.answers[host] ?? []
            if answers.count > 1 {
                state.answers[host] = Array(answers.dropFirst())
            }
            return answers.first ?? Answer(status: 500)
        }
        var headers = answer.headers
        headers["Location"] = answer.location
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        if let location = answer.location.flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.timeLimit(.minutes(1))) struct URLSessionReportTransportTests {
    static let discovery = Data(#"{"schema":1,"accepts":["crash","hang","usage","later"],"maxBytes":65536}"#.utf8)

    @Test func getsThenPostsJSON() async throws {
        let url = ReportsStub.host(answering: [
            ReportsStub.Answer(status: 200, body: Self.discovery), ReportsStub.Answer(status: 201),
        ])
        let transport = URLSessionReportTransport(url: url, version: "0.1.0", configuration: ReportsStub.configuration)
        #expect(await transport.endpoint() == .accepts([.crash, .hang, .usage], maxBytes: 65536))
        let body = Data(#"{"schema":1}"#.utf8)
        #expect(await transport.send(body) == .stored)
        let seen = ReportsStub.seen(url)
        #expect(seen.map(\.method) == ["GET", "POST"])
        #expect(seen.last?.body == body && seen.last?.headers["Content-Type"] == "application/json")
    }

    @Test func sendsTheUserAgentAndNoCookie() async throws {
        let url = ReportsStub.host(answering: [
            ReportsStub.Answer(status: 200, headers: ["Set-Cookie": "id=1; Path=/"], body: Self.discovery),
            ReportsStub.Answer(status: 201),
        ])
        let transport = URLSessionReportTransport(url: url, version: "0.1.0", configuration: ReportsStub.configuration)
        _ = await transport.endpoint()
        _ = await transport.send(Data("{}".utf8))
        for request in ReportsStub.seen(url) {
            #expect(request.headers["User-Agent"] == "OSMates/0.1.0")
            #expect(request.headers.keys.allSatisfy { $0.lowercased() != "cookie" })
        }
    }

    @Test func capsTheDiscoveryAt4KiB() async throws {
        let padded =
            Data(#"{"schema":1,"accepts":["crash"],"maxBytes":65536,"pad":""#.utf8)
            + Data(repeating: 0x61, count: 5000) + Data(#""}"#.utf8)
        let url = ReportsStub.host(answering: [ReportsStub.Answer(status: 200, body: padded)])
        let transport = URLSessionReportTransport(url: url, version: "0.1.0", configuration: ReportsStub.configuration)
        guard case .unreachable = await transport.endpoint() else {
            Issue.record("a discovery past 4 KiB was read")
            return
        }
    }

    // A redirected POST would come back as a GET, which a page or the discovery answers with 200, as for a duplicate.
    @Test func followsNoRedirect() async throws {
        let post = ReportsStub.host(answering: [
            ReportsStub.Answer(status: 302, location: "/moved"), ReportsStub.Answer(status: 200, body: Self.discovery),
        ])
        let sender = URLSessionReportTransport(url: post, version: "0.1.0", configuration: ReportsStub.configuration)
        #expect(await sender.send(Data("{}".utf8)) == .unavailable("it answered 302"))
        #expect(ReportsStub.seen(post).map(\.method) == ["POST"])
        let get = ReportsStub.host(answering: [
            ReportsStub.Answer(status: 301, location: "/moved"), ReportsStub.Answer(status: 200, body: Self.discovery),
        ])
        let asker = URLSessionReportTransport(url: get, version: "0.1.0", configuration: ReportsStub.configuration)
        #expect(await asker.endpoint() == .unreachable("it answered 301"))
        #expect(ReportsStub.seen(get).count == 1)
    }

    @Test func mapsEveryStatus() async throws {
        let discoveries: [(ReportsStub.Answer, ReportDiscovery)] = [
            (ReportsStub.Answer(status: 404), .missing),
            (ReportsStub.Answer(status: 503, headers: ["Retry-After": "3600"]), .wait(.seconds(3600))),
            (ReportsStub.Answer(status: 429), .wait(nil)),
            (ReportsStub.Answer(status: 500), .unreachable("it answered 500")),
            (
                ReportsStub.Answer(status: 200, body: Data("{}".utf8)),
                .unreachable("its answer is not a discovery of schema 1")
            ),
        ]
        for (answer, expected) in discoveries {
            let url = ReportsStub.host(answering: [answer])
            let transport = URLSessionReportTransport(
                url: url, version: "0.1.0", configuration: ReportsStub.configuration)
            #expect(await transport.endpoint() == expected, "\(answer.status)")
        }
        let posts: [(ReportsStub.Answer, ReportSendOutcome)] = [
            (ReportsStub.Answer(status: 201), .stored), (ReportsStub.Answer(status: 200), .duplicate),
            (ReportsStub.Answer(status: 400), .refused(400)), (ReportsStub.Answer(status: 413), .refused(413)),
            (ReportsStub.Answer(status: 415), .refused(415)),
            (ReportsStub.Answer(status: 429, headers: ["Retry-After": "60"]), .wait(.seconds(60))),
            (ReportsStub.Answer(status: 503), .wait(nil)),
            (ReportsStub.Answer(status: 429, headers: ["Retry-After": "+60"]), .wait(nil)),
            (ReportsStub.Answer(status: 503, headers: ["Retry-After": "-1"]), .wait(nil)),
            (ReportsStub.Answer(status: 404), .unavailable("it answered 404")),
        ]
        for (answer, expected) in posts {
            let url = ReportsStub.host(answering: [answer])
            let transport = URLSessionReportTransport(
                url: url, version: "0.1.0", configuration: ReportsStub.configuration)
            #expect(await transport.send(Data("{}".utf8)) == expected, "\(answer.status)")
        }
    }
}
