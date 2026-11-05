import Foundation
import Synchronization

// osmates.com's beta API for URLSessionBetaService's tests, one host per test, keeping each request.
public final class FakeBetaSite: URLProtocol {
    public struct Answer: Sendable {
        public var status: Int
        public var headers: [String: String] = [:]
        public var body = Data()
        // A redirect to this URL, which the URL loading system asks the task's delegate about.
        public var location: URL?

        public init(status: Int, headers: [String: String] = [:], body: Data = Data(), location: URL? = nil) {
            self.status = status
            self.headers = headers
            self.body = body
            self.location = location
        }
    }

    public struct Seen: Sendable {
        public var method: String
        public var path: String
        public var headers: [String: String]
        public var body: Data
    }

    private static let state = Mutex<(answers: [String: [Answer]], seen: [String: [Seen]])>(([:], [:]))

    public static func site(answering answers: [Answer]) -> URL {
        let host = "\(UUID().uuidString.lowercased()).test"
        state.withLock { $0.answers[host] = answers }
        return URL(string: "https://\(host)") ?? URL(filePath: "/")
    }

    public static func seen(_ site: URL) -> [Seen] {
        state.withLock { $0.seen[site.host() ?? ""] ?? [] }
    }

    public static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeBetaSite.self]
        return configuration
    }

    public static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Answer {
        Answer(
            status: status, headers: headers.merging(["Content-Type": "application/json"]) { $1 }, body: Data(text.utf8)
        )
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".test") == true
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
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
        let seen = Seen(
            method: request.httpMethod ?? "", path: request.url?.path() ?? "",
            headers: request.allHTTPHeaderFields ?? [:], body: body)
        let answer = Self.state.withLock { state -> Answer in
            state.seen[host, default: []].append(seen)
            let answers = state.answers[host] ?? []
            if answers.count > 1 {
                state.answers[host] = Array(answers.dropFirst())
            }
            return answers.first ?? Answer(status: 500)
        }
        var headers = answer.headers
        headers["Location"] = answer.location?.absoluteString
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        if let location = answer.location {
            var next = request
            next.url = location
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override public func stopLoading() {}
}
